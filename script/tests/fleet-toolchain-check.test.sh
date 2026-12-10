#!/usr/bin/env bash
# fleet-toolchain-check.sh with stubbed versions, fake ssh, and fake tools (no network).
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }

mkdir -p "$tmp/state" "$tmp/ws-empty"
export FLEET_DRIFT_WORKSPACES="$tmp/ws-empty" NODE_MODULES_STORE="$tmp/store-empty"
unset FLEET_ISSUE_REPO WRAP_UP_ISSUE_REPO
printf 'coordinator coord-a\n' > "$tmp/state/coordinator.conf"
export AGENT_STATE_DIR="$tmp/state"
printf '%s\n' '{"hosts":["worker-a","coord-a"],"repos":[]}' > "$tmp/fleet.json"
export FLEET_PULL_CONFIG="$tmp/fleet.json"
DOTFILES_DIR="$(cd "$here/.." && pwd)"
export DOTFILES_DIR
export FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253
export FLEET_TOOLCHAIN_LATEST_BUN=1.4.4
export FLEET_TOOLCHAIN_LATEST_NODE=24.22.1
export FLEET_TOOLCHAIN_LATEST_PYTHON3=3.15.2

base_tools='"git":"2.56.0","gh":"2.103.3","jq":"1.8.2","python3":"3.15.2","shellcheck":"0.11.0","claude":"2.1.319","agent":"2026.11.05-86047df","agy":"1.5.3","grok":"0.1.0"'

export FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.251\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/ssh"; chmod +x "$tmp/ssh"
export FLEET_TOOLCHAIN_RUN="$tmp/ssh"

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

# Fake tools + fake ssh: checks all 11 tools.
fake_bin="$tmp/fake-bin"
mkdir -p "$fake_bin"
cat > "$fake_bin/hostname" <<'EOS'
#!/usr/bin/env bash
echo "coord-a"
EOS
chmod +x "$fake_bin/hostname"

real_jq=$(command -v jq)
real_python3=$(command -v python3)

make_tool() {
  local dir=$1 name=$2 out_line=$3
  cat > "$dir/$name" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then
  printf '%s\n' "$out_line"
  exit 0
fi
EOS
  if [ "$name" = "jq" ]; then
    printf 'exec %q "$@"\n' "$real_jq" >> "$dir/$name"
  elif [ "$name" = "python3" ]; then
    printf 'exec %q "$@"\n' "$real_python3" >> "$dir/$name"
  fi
  chmod +x "$dir/$name"
}

make_tool "$fake_bin" git "git version 2.56.0"
make_tool "$fake_bin" gh "gh version 2.103.3"
make_tool "$fake_bin" jq "jq-1.8.2"
make_tool "$fake_bin" python3 "Python 3.15.2"
make_tool "$fake_bin" shellcheck $'ShellCheck\nversion: 0.11.0'
make_tool "$fake_bin" bun "1.4.4"
make_tool "$fake_bin" node "v24.22.1"
make_tool "$fake_bin" orca "1.4.253"
make_tool "$fake_bin" claude "2.1.319 (Claude Code)"
make_tool "$fake_bin" agent "2026.11.05-86047df"
make_tool "$fake_bin" agy "1.5.3"
make_tool "$fake_bin" grok "0.1.0"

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
apply_log="$tmp/apply.log"
: > "$apply_log"
printf '#!/usr/bin/env bash\necho claude\n' > "$fake_bin/ps"; chmod +x "$fake_bin/ps"
for cli in brew bun claude agent agy orca; do
  cat > "$fake_bin/$cli" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then
  echo "1.0.0"
  exit 0
fi
echo "$cli \$*" >> "$apply_log"
EOS
  chmod +x "$fake_bin/$cli"
done
fake_dotfiles="$tmp/fake-dotfiles"
mkdir -p "$fake_dotfiles/script"
cp "$here/fleet-toolchain-check.sh" "$fake_dotfiles/script/"
mkdir -p "$fake_dotfiles/script/lib"
cp "$here/lib/find-orca-dir.sh" "$here/lib/app-path.sh" "$fake_dotfiles/script/lib/"
mkdir -p "$fake_dotfiles/bin"
cp "$here/../bin/agy" "$fake_dotfiles/bin/agy"
cat > "$fake_dotfiles/script/bootstrap-asdf-tools.sh" <<EOS
#!/usr/bin/env bash
echo "bootstrap-asdf-tools \$*" >> "$apply_log"
EOS
chmod +x "$fake_dotfiles/script/bootstrap-asdf-tools.sh"
printf '%s\n' '{"hosts":[],"repos":[]}' > "$tmp/fleet-local-only.json"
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
check "--update-agy says nothing when the host is still signed in" "$([ -z "$out_in" ]; echo $?)"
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

# 842: --apply prints a failing command, swaps Apple jq for Homebrew jq,
# and moves a peer below the coordinator to the coordinator's claude and bun, never past it
peer_bin="$tmp/peer-bin"; mkdir -p "$peer_bin"
peer_log="$tmp/peer-apply.log"; : > "$peer_log"; : > "$apply_log"
for cli in brew bun claude agent agy orca curl; do
  cat > "$peer_bin/$cli" <<EOS
#!/usr/bin/env bash
[ "\${1:-}" = "--version" ] && { echo "1.0.0"; exit 0; }
echo "$cli \$*" >> "$peer_log"
[ "$cli" = curl ] && echo 'echo "bun-install \$*" >> "$peer_log"'
exit 0
EOS
  chmod +x "$peer_bin/$cli"
done
printf '#!/usr/bin/env bash\necho "jq-1.7.1-apple"\n' > "$peer_bin/jq"; chmod +x "$peer_bin/jq"
cat > "$fake_bin/claude" <<EOS
#!/usr/bin/env bash
[ "\${1:-}" = "--version" ] && { echo "1.0.0"; exit 0; }
echo "claude \$*" >> "$apply_log"
echo "network down" >&2
exit 1
EOS
chmod +x "$fake_bin/claude"
cat > "$tmp/peer-ssh" <<EOS
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do case "\$1" in -o) shift 2 ;; -*) shift ;; *) shift; break ;; esac; done
PATH="$peer_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$peer_bin:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$peer_bin" /bin/bash -c "\${*: -1}"
EOS
chmod +x "$tmp/peer-ssh"
printf '%s\n' '{"hosts":["worker-a"],"repos":[]}' > "$tmp/fleet-peer.json"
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
check "842 a dead ssh during apply is printed" \
  "$(echo "$dead_out" | grep -q 'worker-a apply: stopped with exit 255: Connection reset by peer'; echo $?)"

# 842: a peer runs bootstrap from its own home, not the coordinator's absolute path
home_a="$tmp/home-a"; home_b="$tmp/home-b"
mkdir -p "$home_a/dotfiles/script/lib" "$home_b/dotfiles/script"
cp "$fake_dotfiles/script/fleet-toolchain-check.sh" "$home_a/dotfiles/script/"
cp "$fake_dotfiles/script/lib/find-orca-dir.sh" "$fake_dotfiles/script/lib/app-path.sh" "$home_a/dotfiles/script/lib/"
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
cat > "$orca_bin_dir/pgrep" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
chmod +x "$orca_bin_dir/uname" "$orca_bin_dir/ps" "$orca_bin_dir/curl" "$orca_bin_dir/ditto" "$orca_bin_dir/yay" "$orca_bin_dir/pgrep"
cat > "$tmp/orca-ssh" <<EOS
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do case "\$1" in -o) shift 2 ;; -*) shift ;; *) host=\$1; shift; break ;; esac; done
STUB_HOST=\$host PATH="$orca_bin_dir:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$orca_bin_dir:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$orca_bin_dir" \
  FLEET_ORCA_APP="$tmp/apps/Orca.app" /bin/bash -c "\${*: -1}"
EOS
chmod +x "$tmp/orca-ssh"
mkdir -p "$tmp/coord-apps/Orca.app/Contents"
orca_apply() { # <worker orca> -> output of --apply with coord-a (local, logged as "local") at 1.4.253 and latest 1.4.255
  STUB_HOST=local PATH="$orca_bin_dir:$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$orca_bin_dir:$fake_bin:/usr/bin:/bin" \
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
check "842 Linux without yay exits 0" "$orca_rc"
: > "$orca_log"
orca_apply 1.4.253 >/dev/null
check "842 peer level with the coordinator leaves Orca alone" "$(grep -qE '^worker-a (curl|yay)' "$orca_log" && echo 1 || echo 0)"
check "842 idle coordinator below latest upgrades Orca to latest" \
  "$(grep -q '^local curl .*releases/download/v1.4.255/' "$orca_log"; echo $?)"
: > "$orca_log"
orca_apply 1.4.256 >/dev/null
check "842 peer above the coordinator is never downgraded" "$(grep -qE '^worker-a (curl|yay)' "$orca_log" && echo 1 || echo 0)"

# Latest Node is the newest LTS on the pinned major, never a newer LTS major.
pin_home="$tmp/pin-home"; mkdir -p "$pin_home"
printf 'nodejs 24.0.0\n' > "$pin_home/.tool-versions"
printf '%s\n' '[{"version":"v26.13.0","lts":"Wolf"},{"version":"v25.9.0","lts":false},{"version":"v24.22.2","lts":"Krypton"},{"version":"v24.22.1","lts":"Krypton"}]' > "$tmp/node-index.json"
node_vers() { # <coord node> <worker node>
  printf '{"coord-a": {%s, "orca": "1.4.253", "bun": "1.4.4", "node": "%s"}, "worker-a": {%s, "orca": "1.4.253", "bun": "1.4.4", "node": "%s"}}' \
    "$base_tools" "$1" "$base_tools" "$2"
}
node_out=$(FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 FLEET_TOOLCHAIN_LATEST_NODE='' FLEET_TOOLCHAIN_NODE_INDEX="$tmp/node-index.json" \
  FLEET_TOOLCHAIN_VERSIONS="$(node_vers 24.22.1 24.22.1)" DOTFILES_DIR="$pin_home" "$here/fleet-toolchain-check.sh" 2>&1)
check "latest node stays on the pinned major" \
  "$(echo "$node_out" | grep -q 'coord-a node 24.22.1 is below latest 24.22.2'; echo $?)"
check "a newer LTS major does not flag the pinned major" \
  "$(echo "$node_out" | grep -q '26.13.0' && echo 1 || echo 0)"

# shellcheck source=script/lib/find-orca-dir.sh disable=SC1091
. "$here/lib/find-orca-dir.sh"
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
orca_stub_home="$tmp/orca-home"
mkdir -p "$orca_stub_home/.orca/cli/bin" "$tmp/orca-app/bin"
printf '#!/usr/bin/env bash\necho orca version 1.4.247\n' > "$orca_stub_home/.orca/cli/bin/orca"
printf '#!/usr/bin/env bash\necho orca version 1.4.253\n' > "$tmp/orca-app/bin/orca"
chmod +x "$orca_stub_home/.orca/cli/bin/orca" "$tmp/orca-app/bin/orca"
export HOME="$orca_stub_home"
export PATH="$orca_stub_home/.orca/cli/bin:$PATH"
export FLEET_ORCA_APP_BIN="$tmp/orca-app/bin"
local_ver=$(orca_version_local | sed -E 's/.*([0-9]+\.[0-9]+\.[0-9]+).*/\1/')
check "677 orca prefers app CLI over stale ~/.orca/cli/bin" "$([ "$local_ver" = 1.4.253 ] && echo 0 || echo 1)"

# 842: run on the coordinator, the check writes its tool versions to the state dir as the fleet floor
me_host=$(hostname -s)
mkdir -p "$tmp/floor-state"
printf 'coordinator %s\n' "$me_host" >"$tmp/floor-state/coordinator.conf"
printf '{"hosts":["%s","worker-a"],"repos":[]}\n' "$me_host" >"$tmp/floor-fleet.json"
floor_versions="{
  \"$me_host\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.251\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}"
AGENT_STATE_DIR="$tmp/floor-state" FLEET_PULL_CONFIG="$tmp/floor-fleet.json" FLEET_TOOLCHAIN_VERSIONS="$floor_versions" \
  "$here/fleet-toolchain-check.sh" >/dev/null 2>&1
check "842 coordinator writes fleet-floor.json with its own versions" \
  "$(jq -e --arg h "$me_host" '.host == $h and .tools.claude == "2.1.319" and .tools.orca == "1.4.253" and (.tools | has("git"))' \
    "$tmp/floor-state/fleet-floor.json" >/dev/null 2>&1; echo $?)"
mkdir -p "$tmp/peer-state"
printf 'coordinator worker-a\n' >"$tmp/peer-state/coordinator.conf"
AGENT_STATE_DIR="$tmp/peer-state" FLEET_PULL_CONFIG="$tmp/floor-fleet.json" FLEET_TOOLCHAIN_VERSIONS="$floor_versions" \
  "$here/fleet-toolchain-check.sh" >/dev/null 2>&1
check "842 a peer run leaves the state dir without a floor file" \
  "$([ ! -e "$tmp/peer-state/fleet-floor.json" ] && echo 0 || echo 1)"

# 1075: a host whose runtime.conf lacks E2E_SHARD fails the check and is named; a host with it or with no runtime.conf passes
shard_out=$(FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"e2e_shard\": \"ok\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"e2e_shard\": \"missing\"}
}" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1); shard_rc=$?
check "1075 missing E2E_SHARD names the host" "$(echo "$shard_out" | grep -q 'worker-a runtime.conf has no E2E_SHARD'; echo $?)"
check "1075 missing E2E_SHARD fails the check" "$([ "$shard_rc" != 0 ] && echo 0 || echo 1)"
check "1075 host with E2E_SHARD is not named" "$(echo "$shard_out" | grep -q 'coord-a runtime.conf' && echo 1 || echo 0)"
FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" >/dev/null 2>&1
check "1075 hosts with no runtime.conf pass" "$?"

# 1075: the real probe reports the shard line without printing any value
rt_home="$tmp/rt"; mkdir -p "$rt_home"
printf 'SECRET_KEY=hunter2\nE2E_SHARD=s2\n' >"$rt_home/runtime.conf"
probe_ok=$(FLEET_REGRESSION_HOME="$rt_home" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
printf 'SECRET_KEY=hunter2\n' >"$rt_home/runtime.conf"
probe_miss=$(FLEET_REGRESSION_HOME="$rt_home" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
probe_none=$(FLEET_REGRESSION_HOME="$tmp/none" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "1075 probe prints e2e_shard ok" "$(echo "$probe_ok" | grep -qx 'e2e_shard ok'; echo $?)"
check "1075 probe prints e2e_shard missing" "$(echo "$probe_miss" | grep -qx 'e2e_shard missing'; echo $?)"
check "1075 probe prints nothing without runtime.conf" "$(echo "$probe_none" | grep -q e2e_shard && echo 1 || echo 0)"
check "1075 probe never prints values" "$(echo "$probe_ok$probe_miss" | grep -q hunter2 && echo 1 || echo 0)"

# 1142: --apply installs the coordinator's node on a peer below it, even when the peer's dotfiles pin is stale
: > "$apply_log"
node_bin=$peer_bin; node_home="$tmp/node-home"; mkdir -p "$node_home"
printf '#!/usr/bin/env bash\necho "asdf $*" >> %q\n[ "${1:-}" = list ] && echo "  24.22.2"\nexit 0\n' "$apply_log" > "$node_bin/asdf"
chmod +x "$node_bin/asdf"
printf 'python 3.15.2\nnodejs 24.22.2\n' > "$node_home/.tool-versions"
node_peer_apply() { # <worker node> <coordinator node> -> runs --apply against fake-dotfiles; asdf calls land in $apply_log
  HOME="$node_home" PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$node_bin:$fake_bin:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$fake_bin" \
    DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/peer-ssh" \
    FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"$2\"},
      \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"$1\"}}" \
    "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply >/dev/null 2>&1
}
node_peer_apply 24.22.2 24.22.3
check "1142 peer below the coordinator installs the coordinator's node" \
  "$(grep -q '^asdf install nodejs 24.22.3' "$apply_log"; echo $?)"
check "1142 peer below the coordinator gets its ~/.tool-versions node moved" \
  "$(grep -qx 'nodejs 24.22.3' "$node_home/.tool-versions"; echo $?)"
check "1142 other ~/.tool-versions lines are kept" "$(grep -qx 'python 3.15.2' "$node_home/.tool-versions"; echo $?)"
: > "$apply_log"; printf 'nodejs 24.22.2\n' > "$node_home/.tool-versions"
node_peer_apply 24.22.3 24.22.3
check "1142 peer level with the coordinator installs no node" \
  "$(grep -q '^asdf install' "$apply_log" && echo 1 || echo 0)"
check "1142 peer level with the coordinator keeps its node line" "$(grep -qx 'nodejs 24.22.2' "$node_home/.tool-versions"; echo $?)"

# 1142: the probe reads node from $HOME, so a repo checkout pinning a node the host lacks cannot make it unreadable
probe_bin="$tmp/probe-bin"; mkdir -p "$probe_bin" "$tmp/probe-cwd"
printf '#!/usr/bin/env bash\n[ -f .tool-versions ] && { echo "No version is set for command node" >&2; exit 1; }\necho v24.22.3\n' > "$probe_bin/node"
chmod +x "$probe_bin/node"
printf 'nodejs 24.99.9\n' > "$tmp/probe-cwd/.tool-versions"
probe_node=$(cd "$tmp/probe-cwd" && FLEET_TOOLCHAIN_PATH="$probe_bin:/usr/bin:/bin" HOME="$tmp/orca-home" bash "$here/lib/toolchain-probe.sh" 2>/dev/null | grep '^node ')
check "1142 probe reports node from a directory pinning a missing version" "$([ "$probe_node" = 'node ok 24.22.3' ]; echo $?)"


# 2221: install drift report and alerts. Stub drift lines stand in for a host's probe output.
gh_bin="$tmp/gh-bin"; gh_log="$tmp/gh.log"; mkdir -p "$gh_bin"
cat > "$gh_bin/gh" <<EOG
#!/usr/bin/env bash
echo "gh \$*" >> "$gh_log"
case "\$1 \$2" in
  "issue list") echo "\${GH_OPEN_JSON:-[]}" ;;
  "repo view") echo "\${GH_PRIVATE:-true}" ;;
esac
EOG
chmod +x "$gh_bin/gh"
drift_run() { # <worker-a drift lines as a json array>: prints the report, logs gh calls
  : > "$gh_log"
  PATH="$gh_bin:$PATH" FLEET_ISSUE_REPO="${DRIFT_REPO-owner/private}" FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
    \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"drift\": $1}}" \
    FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" --drift 2>&1
}
creates() { grep -c '^gh issue create' "$gh_log"; }
g_out=$(drift_run '["drift_nm_kb 47185920", "drift_store_kb 1048576", "drift_store_unused 2", "drift_free_kb 209715200"]')
check "G1 45 GB of node_modules opens one issue in the private repo" \
  "$([ "$(creates)" = 1 ] && grep -q '^gh issue create --repo owner/private --title toolchain: node_modules over 40 GB on worker-a' "$gh_log"; echo $?)"
check "report line names node_modules, store, unused entries and free disk" \
  "$(echo "$g_out" | grep -q 'worker-a node_modules 45.0G (store 1.0G, 2 entries no worktree uses), free disk 200.0G'; echo $?)"
g_out=$(drift_run '["drift_nm_kb 1048576", "drift_free_kb 50331648"]')
check "G2 48 GB free opens one issue" \
  "$([ "$(creates)" = 1 ] && grep -q 'title toolchain: free disk under 50 GB on worker-a' "$gh_log"; echo $?)"
drift_run '["drift_nm_kb 47185920", "drift_free_kb 50331648"]' >/dev/null
check "G1+G2 two conditions open two issues" "$([ "$(creates)" = 2 ]; echo $?)"
drift_run '["drift_nm_kb 41943040", "drift_free_kb 209715200"]' >/dev/null
check "exactly 40 GB opens no issue" "$([ "$(creates)" = 0 ]; echo $?)"
GH_OPEN_JSON='[{"title":"toolchain: node_modules over 40 GB on worker-a"}]' drift_run '["drift_nm_kb 47185920", "drift_free_kb 209715200"]' >/dev/null
check "G3 the same condition with an open issue opens none" "$([ "$(creates)" = 0 ]; echo $?)"
g_out=$(DRIFT_REPO='' drift_run '["drift_nm_kb 47185920", "drift_free_kb 209715200"]')
check "G4 issue repo unset: no issue, one log line" \
  "$([ "$(creates)" = 0 ] && [ "$(echo "$g_out" | grep -c 'no issue repo is set')" = 1 ]; echo $?)"
g_out=$(GH_PRIVATE=false drift_run '["drift_nm_kb 47185920", "drift_free_kb 209715200"]')
check "G4 issue repo not private: no issue, one log line" \
  "$([ "$(creates)" = 0 ] && [ "$(echo "$g_out" | grep -c 'is not private')" = 1 ]; echo $?)"
g_out=$(drift_run '["drift_node_extra 18.0.0", "drift_node_extra 20.1.0", "drift_node_path /opt/homebrew/bin/node", "drift_brew_bun", "drift_nm_kb 1048576", "drift_free_kb 209715200"]')
check "G5 report lists extra node versions" "$(echo "$g_out" | grep -q 'worker-a node versions outside the keep set: 18.0.0 20.1.0'; echo $?)"
check "G5 report lists a non asdf node first on PATH" "$(echo "$g_out" | grep -q 'worker-a first node on PATH is not from asdf: /opt/homebrew/bin/node'; echo $?)"
check "G5 report lists a brew bun" "$(echo "$g_out" | grep -q 'worker-a bun is installed by brew'; echo $?)"
g_out=$(drift_run '[]')
check "a host with no drift lines adds no report lines" "$(echo "$g_out" | grep -q 'node_modules' && echo 1 || echo 0)"

# 2221: the real probe on a fixture host: detection, one count for a clone, link and entry, and nothing removed
gx="$tmp/gx"; mkdir -p "$gx/home" "$gx/dot/script" "$gx/sys" "$gx/asdfbin" "$gx/ws/proj/wt1/web" "$gx/ws/proj/wt2/web" "$gx/ws/proj/wt3/web" "$gx/ws/proj/wt4/web" "$gx/store/proj-web/keyA" "$gx/store/proj-web/keyB" "$gx/store/proj-web/keyC"
cp "$here/prune-node-versions.sh" "$gx/dot/script/"
printf 'nodejs 22.5.0\n' > "$gx/dot/.tool-versions"
cat > "$gx/asdfbin/asdf" <<'EOA'
#!/usr/bin/env bash
[ "$1 $2" = "list nodejs" ] && printf '  18.0.0\n  20.1.0\n *22.5.0\n'
exit 0
EOA
printf '#!/usr/bin/env bash\n[ "$1 $2 $3" = "list --formula bun" ] && exit 0\nexit 1\n' > "$gx/asdfbin/brew"
printf '#!/usr/bin/env bash\necho v22.5.0\n' > "$gx/sys/node"
chmod +x "$gx/asdfbin"/* "$gx/sys/node"
dd if=/dev/zero of="$gx/store/proj-web/keyA/blob" bs=1024 count=1024 2>/dev/null; mkdir -p "$gx/store/proj-web/keyA/node_modules"
mv "$gx/store/proj-web/keyA/blob" "$gx/store/proj-web/keyA/node_modules/blob"
mkdir -p "$gx/store/proj-web/keyB/node_modules" "$gx/store/proj-web/keyC/node_modules"
ln -s "$gx/store/proj-web/keyA/node_modules" "$gx/ws/proj/wt1/web/node_modules"
mkdir -p "$gx/ws/proj/wt2/web/node_modules"; printf 'proj-web/keyA' > "$gx/ws/proj/wt2/web/node_modules/.node-modules-store-key"
dd if=/dev/zero of="$gx/ws/proj/wt2/web/node_modules/blob" bs=1024 count=1024 2>/dev/null
mkdir -p "$gx/ws/proj/wt3/web/node_modules"; dd if=/dev/zero of="$gx/ws/proj/wt3/web/node_modules/blob" bs=1024 count=2048 2>/dev/null
mkdir -p "$gx/ws/proj/wt4/web/node_modules"; printf 'proj-web/keyB' > "$gx/ws/proj/wt4/web/node_modules/.node-modules-store-key"
# Not $gx/home: the version tools the probe runs (gh writes ~/.local/state/gh/device-id) keep their own state there on a host that has them, such as the Linux runner. The drift scan reads the workspaces, the store and the asdf folder, so those are what it must leave untouched.
snap() { (cd "$gx" && find . -path ./home -prune -o -print | sort && find . -path ./home -prune -o -type f -exec cksum {} + | sort) | cksum; }
before=$(snap)
probe_real=$(cd "$gx/home" && FLEET_DRIFT=1 HOME="$gx/home" DOTFILES_DIR="$gx/dot" ASDF_DATA_DIR="$gx/asdf" NODE_MODULES_STORE="$gx/store" \
  FLEET_DRIFT_WORKSPACES="$gx/ws" FLEET_TOOLCHAIN_PATH="$gx/asdfbin:/usr/bin:/bin" PATH="$gx/sys:/usr/bin:/bin" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "G5 probe lists the node version outside the keep set" \
  "$([ "$(echo "$probe_real" | grep '^drift_node_extra')" = 'drift_node_extra 18.0.0' ]; echo $?)"
check "G5 probe flags a non asdf node first on PATH" "$(echo "$probe_real" | grep -qx "drift_node_path $gx/sys/node"; echo $?)"
check "G5 probe flags a brew bun" "$(echo "$probe_real" | grep -qx drift_brew_bun; echo $?)"
check "G5 probe counts the one store entry no worktree uses" "$(echo "$probe_real" | grep -qx 'drift_store_unused 1'; echo $?)"
nm=$(echo "$probe_real" | awk '$1 == "drift_nm_kb" { print $2 }')
check "G6 a link, a clone and their store entry count once: entry 1 MB plus real folder 2 MB" \
  "$([ "${nm:-0}" -ge 3072 ] && [ "${nm:-0}" -lt 3300 ]; echo $?)"
check "G5 probe removes no file" "$([ "$(snap)" = "$before" ]; echo $?)"
probe_off=$(cd "$gx/home" && HOME="$gx/home" DOTFILES_DIR="$gx/dot" FLEET_TOOLCHAIN_PATH="$gx/asdfbin:/usr/bin:/bin" PATH="$gx/sys:/usr/bin:/bin" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "probe prints no drift lines unless FLEET_DRIFT=1 (session-sync stays fast)" "$(echo "$probe_off" | grep -q '^drift_' && echo 1 || echo 0)"

# elon-startup treats any output as a problem: the startup call (no --drift) prints nothing on a clean fleet, and --drift is what adds the size line.
drift_off=$(PATH="$gh_bin:$PATH" FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
    \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"drift\": [\"drift_nm_kb 1048576\", \"drift_free_kb 209715200\"]}}" \
  FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1)
check "startup call (no --drift) prints nothing on a clean fleet" "$([ -z "$drift_off" ]; echo $?)"
drift_on=$(drift_run '["drift_nm_kb 1048576", "drift_free_kb 209715200"]')
check "--drift adds the per host size line" "$(echo "$drift_on" | grep -q 'worker-a node_modules 1.0G'; echo $?)"

# The ssh payload starts with FLEET_DRIFT=1 only with --drift (the probe text itself mentions it in comments).
cat > "$tmp/capture-ssh" <<'EOC'
#!/usr/bin/env bash
printf '%s\n' "${*: -1}" > "$PAYLOAD_OUT"
exit 0
EOC
chmod +x "$tmp/capture-ssh"
payload_run() { # [--drift]: the command string the sender passes to ssh for worker-a
  rm -f "$tmp/payload.out"
  env -u FLEET_TOOLCHAIN_VERSIONS PAYLOAD_OUT="$tmp/payload.out" DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/capture-ssh" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 \
    "$here/fleet-toolchain-check.sh" "$@" >/dev/null 2>&1
  cat "$tmp/payload.out" 2>/dev/null
}
payload_off=$(payload_run); payload_on=$(payload_run --drift)
check "ssh payload without --drift is the probe and has no FLEET_DRIFT=1" \
  "$([ -n "$payload_off" ] && ! echo "$payload_off" | head -1 | grep -qx FLEET_DRIFT=1; echo $?)"
check "ssh payload with --drift carries FLEET_DRIFT=1" "$(echo "$payload_on" | head -1 | grep -qx FLEET_DRIFT=1; echo $?)"

# 2430: Orca daemon hygiene probing, reporting, safe dead-only pruning, and idle orca_mac() daemon shutdown
hyg="$tmp/hyg"
mkdir -p "$hyg/bin" "$hyg/support/daemon" "$hyg/support/daemon-host/macos/terminal-host-aaa111" \
  "$hyg/support/daemon-host/macos/terminal-host-bbb222" "$hyg/support/daemon-host/macos/terminal-host-ccc333" \
  "$hyg/remote/orcad-live111" "$hyg/remote/orcad-dead222"
: > "$hyg/support/daemon/daemon-v74.sock"
: > "$hyg/support/daemon/daemon-v74.pid"
: > "$hyg/support/daemon/daemon-v72.sock"
: > "$hyg/support/daemon/daemon-v72.pid"
: > "$hyg/support/daemon/pty-host-v1.sock"

cat > "$hyg/bin/ps-mac-mismatch" <<'EOP'
#!/usr/bin/env bash
printf '%s\n' \
  "11320 /Users/u/Library/Application Support/orca/daemon-host/macos/terminal-host-aaa111/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --socket /Users/u/Library/Application Support/orca/daemon/daemon-v74.sock" \
  "91158 /Users/u/Library/Application Support/orca/daemon-host/macos/terminal-host-bbb222/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen /Users/u/Library/Application Support/orca/daemon/pty-host-v1.sock"
EOP
cat > "$hyg/bin/ps-mac-clean" <<'EOP'
#!/usr/bin/env bash
printf '%s\n' \
  "11320 /Users/u/Library/Application Support/orca/daemon-host/macos/terminal-host-aaa111/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --socket /Users/u/Library/Application Support/orca/daemon/daemon-v74.sock" \
  "91158 /Users/u/Library/Application Support/orca/daemon-host/macos/terminal-host-aaa111/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen /Users/u/Library/Application Support/orca/daemon/pty-host-v1.sock"
EOP
cat > "$hyg/bin/ps-linux" <<'EOP'
#!/usr/bin/env bash
printf '%s\n' "4321 /home/u/.orca-remote/orcad-live111/orcad --listen"
EOP
lctl_log="$hyg/launchctl.log"; : > "$lctl_log"
cat > "$hyg/bin/launchctl-stale" <<EOL
#!/usr/bin/env bash
if [ "\${1:-}" = list ]; then
  printf '11320\t0\tcom.stablyai.orca.terminal.abc.v74\n'
  printf -- '-\t0\tcom.stablyai.orca.terminal.abc.v72\n'
  printf -- '-\t0\tcom.stablyai.orca.terminal.abc.v74\n'
  printf -- '-\t0\tcom.stablyai.orca.ShipIt\n'
  exit 0
fi
echo "launchctl \$*" >> "$lctl_log"
# Force bootout to fail so fallback to remove is also exercised
[ "\${1:-}" = bootout ] && exit 1
exit 0
EOL
cat > "$hyg/bin/launchctl-clean" <<'EOL'
#!/usr/bin/env bash
if [ "${1:-}" = list ]; then
  printf '11320\t0\tcom.stablyai.orca.terminal.abc.v74\n'
  exit 0
fi
exit 0
EOL
chmod +x "$hyg/bin/"*

probe_mac=$(FLEET_PROBE_OS=Darwin FLEET_PROBE_PS_CMD="$hyg/bin/ps-mac-mismatch" \
  FLEET_PROBE_LAUNCHCTL_CMD="$hyg/bin/launchctl-stale" \
  FLEET_ORCA_SUPPORT_DIR="$hyg/support" \
  bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "2430 probe detects macOS orca-terminal-host vs Orca Agents mismatch" \
  "$(echo "$probe_mac" | grep -qx 'orca_daemon_mismatch terminal-host-bbb222 terminal-host-aaa111'; echo $?)"
check "2430 probe detects stale unloaded launchd job v72" \
  "$(echo "$probe_mac" | grep -qx 'orca_stale_launchd com.stablyai.orca.terminal.abc.v72'; echo $?)"
check "2430 probe never flags unloaded launchd job matching live v74" \
  "$(echo "$probe_mac" | grep -q 'orca_stale_launchd .*v74' && echo 1 || echo 0)"
check "2430 probe detects stale daemon-v72 files" \
  "$(echo "$probe_mac" | grep -qx 'orca_stale_daemon_file daemon-v72.sock'; echo $?)"
check "2430 probe never flags live daemon-v74 or pty-host-v1 files" \
  "$(echo "$probe_mac" | grep -qE 'orca_stale_daemon_file (daemon-v74|pty-host-v1)' && echo 1 || echo 0)"
check "2430 probe detects unused terminal-host-ccc333 dir" \
  "$(echo "$probe_mac" | grep -qx 'orca_unused_terminal_host terminal-host-ccc333'; echo $?)"
check "2430 probe never flags live terminal-host dirs" \
  "$(echo "$probe_mac" | grep -qE 'orca_unused_terminal_host terminal-host-(aaa111|bbb222)' && echo 1 || echo 0)"

mkdir -p "$hyg/clean-support/daemon" "$hyg/clean-support/daemon-host/macos/terminal-host-aaa111"
: > "$hyg/clean-support/daemon/daemon-v74.sock"
probe_mac_clean=$(FLEET_PROBE_OS=Darwin FLEET_PROBE_PS_CMD="$hyg/bin/ps-mac-clean" \
  FLEET_PROBE_LAUNCHCTL_CMD="$hyg/bin/launchctl-clean" \
  FLEET_ORCA_SUPPORT_DIR="$hyg/clean-support" \
  bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "2430 clean macOS host emits no orca_* hygiene lines" \
  "$(echo "$probe_mac_clean" | grep -q '^orca_' && echo 1 || echo 0)"

probe_lin=$(FLEET_PROBE_OS=Linux FLEET_PROBE_PS_CMD="$hyg/bin/ps-linux" \
  FLEET_ORCA_REMOTE_DIR="$hyg/remote" \
  bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "2430 probe detects unused Linux orcad dir" \
  "$(echo "$probe_lin" | grep -qx 'orca_unused_orcad orcad-dead222'; echo $?)"
check "2430 probe never flags live Linux orcad dir" \
  "$(echo "$probe_lin" | grep -q 'orca_unused_orcad orcad-live111' && echo 1 || echo 0)"

# 2430: fleet-toolchain-check.sh reports Orca hygiene findings from probe
hyg_report=$(FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\",
    \"orca_hygiene\": [\"orca_daemon_mismatch terminal-host-bbb222 terminal-host-aaa111\", \"orca_stale_launchd com.stablyai.orca.terminal.abc.v72\", \"orca_unused_terminal_host terminal-host-ccc333\"]},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\",
    \"orca_hygiene\": [\"orca_unused_orcad orcad-dead222\"]}
}" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1)
check "2430 check reports macOS daemon mismatch" \
  "$(echo "$hyg_report" | grep -q 'coord-a orca daemon mismatch: orca-terminal-host (terminal-host-bbb222) differs from Orca Agents (terminal-host-aaa111)'; echo $?)"
check "2430 check reports stale launchd job" \
  "$(echo "$hyg_report" | grep -q 'coord-a stale Orca launchd jobs: com.stablyai.orca.terminal.abc.v72'; echo $?)"
check "2430 check reports unused terminal-host dir" \
  "$(echo "$hyg_report" | grep -q 'coord-a unused Orca terminal-host dirs: terminal-host-ccc333'; echo $?)"
check "2430 check reports unused Linux orcad dir" \
  "$(echo "$hyg_report" | grep -q 'worker-a unused Orca orcad dirs: orcad-dead222'; echo $?)"

# 2430: --prune-orca-stale safely removes only dead artifacts on macOS and Linux
prune_mac_out=$(PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_PROBE_OS=Darwin FLEET_PROBE_PS_CMD="$hyg/bin/ps-mac-mismatch" \
  FLEET_PROBE_LAUNCHCTL_CMD="$hyg/bin/launchctl-stale" \
  FLEET_ORCA_SUPPORT_DIR="$hyg/support" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --prune-orca-stale 2>&1)
check "2430 --prune-orca-stale runs bootout then remove fallback on stale launchd job" \
  "$(grep -q 'launchctl bootout gui/.*/com.stablyai.orca.terminal.abc.v72' "$lctl_log" && grep -q 'launchctl remove com.stablyai.orca.terminal.abc.v72' "$lctl_log"; echo $?)"
check "2430 --prune-orca-stale never touches live v74 launchd job" \
  "$(grep -q 'com.stablyai.orca.terminal.abc.v74' "$lctl_log" && echo 1 || echo 0)"
check "2430 --prune-orca-stale deletes stale daemon-v72 files" \
  "$([ ! -e "$hyg/support/daemon/daemon-v72.sock" ] && [ ! -e "$hyg/support/daemon/daemon-v72.pid" ]; echo $?)"
check "2430 --prune-orca-stale keeps live daemon-v74 and pty-host-v1 files" \
  "$([ -e "$hyg/support/daemon/daemon-v74.sock" ] && [ -e "$hyg/support/daemon/pty-host-v1.sock" ]; echo $?)"
check "2430 --prune-orca-stale deletes unused terminal-host-ccc333 dir" \
  "$([ ! -d "$hyg/support/daemon-host/macos/terminal-host-ccc333" ]; echo $?)"
check "2430 --prune-orca-stale keeps live terminal-host dirs" \
  "$([ -d "$hyg/support/daemon-host/macos/terminal-host-aaa111" ] && [ -d "$hyg/support/daemon-host/macos/terminal-host-bbb222" ]; echo $?)"
check "2430 --prune-orca-stale reports pruned artifacts" \
  "$(echo "$prune_mac_out" | grep -q 'coord-a pruned: terminal_host terminal-host-ccc333'; echo $?)"

prune_lin_out=$(PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_PROBE_OS=Linux FLEET_PROBE_PS_CMD="$hyg/bin/ps-linux" \
  FLEET_ORCA_REMOTE_DIR="$hyg/remote" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --prune-orca-stale 2>&1)
check "2430 --prune-orca-stale deletes unused Linux orcad-dead222 dir" \
  "$([ ! -d "$hyg/remote/orcad-dead222" ]; echo $?)"
check "2430 --prune-orca-stale keeps live Linux orcad-live111 dir" \
  "$([ -d "$hyg/remote/orcad-live111" ]; echo $?)"
check "2430 --prune-orca-stale reports pruned Linux orcad dir" \
  "$(echo "$prune_lin_out" | grep -q 'coord-a pruned: orcad orcad-dead222'; echo $?)"

# 2430: --apply also runs safe dead-only prune
mkdir -p "$hyg/support/daemon-host/macos/terminal-host-ddd444"
apply_prune_out=$(PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_PROBE_OS=Darwin FLEET_PROBE_PS_CMD="$hyg/bin/ps-mac-mismatch" \
  FLEET_PROBE_LAUNCHCTL_CMD="$hyg/bin/launchctl-clean" \
  FLEET_ORCA_SUPPORT_DIR="$hyg/support" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply 2>&1)
check "2430 --apply invokes safe dead-only prune" \
  "$([ ! -d "$hyg/support/daemon-host/macos/terminal-host-ddd444" ] && echo "$apply_prune_out" | grep -q 'coord-a pruned: terminal_host terminal-host-ddd444'; echo $?)"

# 2430: idle orca_mac() upgrade stops lingering orca-terminal-host and Orca Agents before relaunching Orca.app
: > "$orca_log"
orca_apply 1.4.251 >/dev/null
pkill_pty_line=$(grep -n '^worker-a pkill -f .*orca-terminal-host' "$orca_log" | head -1 | cut -d: -f1)
pkill_agents_line=$(grep -n '^worker-a pkill -f .*Orca Agents' "$orca_log" | head -1 | cut -d: -f1)
open_line=$(grep -n '^worker-a open -g ' "$orca_log" | head -1 | cut -d: -f1)
check "2430 idle orca_mac() stops orca-terminal-host and Orca Agents before reopening Orca.app" \
  "$([ -n "$pkill_pty_line" ] && [ -n "$pkill_agents_line" ] && [ -n "$open_line" ] && [ "$pkill_pty_line" -lt "$open_line" ] && [ "$pkill_agents_line" -lt "$open_line" ]; echo $?)"

# 2430: command failures never cause false pruning or silent success
cat > "$hyg/bin/ps-fail" <<'EOP'
#!/usr/bin/env bash
exit 1
EOP
cat > "$hyg/bin/launchctl-fail-all" <<'EOL'
#!/usr/bin/env bash
if [ "${1:-}" = list ]; then
  printf '11320\t0\tcom.stablyai.orca.terminal.abc.v74\n'
  printf -- '-\t0\tcom.stablyai.orca.terminal.abc.v72\n'
  exit 0
fi
exit 1
EOL
chmod +x "$hyg/bin/ps-fail" "$hyg/bin/launchctl-fail-all"

probe_ps_fail=$(FLEET_PROBE_OS=Darwin FLEET_PROBE_PS_CMD="$hyg/bin/ps-fail" \
  FLEET_ORCA_SUPPORT_DIR="$hyg/support" \
  bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "2430 probe reports ps failure instead of falsely flagging live dirs" \
  "$(echo "$probe_ps_fail" | grep -qx 'orca_probe_error ps failed' && ! echo "$probe_ps_fail" | grep -q 'orca_unused_terminal_host'; echo $?)"

mkdir -p "$hyg/support/daemon-host/macos/terminal-host-keepme"
prune_ps_fail_out=$(PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_PROBE_OS=Darwin FLEET_PROBE_PS_CMD="$hyg/bin/ps-fail" \
  FLEET_ORCA_SUPPORT_DIR="$hyg/support" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --prune-orca-stale 2>&1)
prune_ps_fail_rc=$?
check "2430 --prune-orca-stale with failing ps deletes nothing and exits non-zero" \
  "$([ "$prune_ps_fail_rc" -ne 0 ] && [ -d "$hyg/support/daemon-host/macos/terminal-host-keepme" ] && echo "$prune_ps_fail_out" | grep -q 'ps failed; skipping Orca stale prune'; echo $?)"

prune_lctl_fail_out=$(PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_PROBE_OS=Darwin FLEET_PROBE_PS_CMD="$hyg/bin/ps-mac-clean" \
  FLEET_PROBE_LAUNCHCTL_CMD="$hyg/bin/launchctl-fail-all" \
  FLEET_ORCA_SUPPORT_DIR="$hyg/clean-support" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --prune-orca-stale 2>&1)
prune_lctl_fail_rc=$?
check "2430 --prune-orca-stale does not report pruned when launchctl bootout and remove both fail" \
  "$([ "$prune_lctl_fail_rc" -ne 0 ] && ! echo "$prune_lctl_fail_out" | grep -q 'pruned: launchd' && echo "$prune_lctl_fail_out" | grep -q 'launchctl bootout/remove failed'; echo $?)"

echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
