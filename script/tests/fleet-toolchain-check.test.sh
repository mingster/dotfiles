#!/usr/bin/env bash
# fleet-toolchain-check.sh with stubbed versions, fake ssh, and fake tools (no network).
# Also covers lib/orca-daemon.sh and lib/toolchain-probe.sh (Orca daemon hygiene, #2430).
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# Nothing below may reach the real Orca folder, processes, launchd or signals (#2430): a temp HOME and Orca
# folders, stub ps, launchctl and kill, and no real Orca.app. The default OS is a Linux host with no Orca release.
mkdir -p "$tmp/home" "$tmp/safe-bin"
export HOME="$tmp/home"
export FLEET_ORCA_SUPPORT_DIR="$tmp/safe-orca/support" FLEET_ORCA_REMOTE_DIR="$tmp/safe-orca/remote"
export APP_PATH_DIRS="$tmp/no-apps" FLEET_ORCA_APP="$tmp/no-apps/Orca.app"
printf '#!/usr/bin/env bash\necho "    1     0 /sbin/launchd"\n' > "$tmp/safe-bin/ps"
printf '#!/usr/bin/env bash\necho "PID Status Label"\n' > "$tmp/safe-bin/launchctl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/safe-bin/kill"
chmod +x "$tmp/safe-bin"/*
export FLEET_PROBE_OS=Linux FLEET_PROBE_PS_CMD="$tmp/safe-bin/ps" \
  FLEET_PROBE_LAUNCHCTL_CMD="$tmp/safe-bin/launchctl" FLEET_PROBE_KILL_CMD="$tmp/safe-bin/kill"
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }
# 2473: an action run that leaves something exits 1 and its last line names it
left_has() { # <output> <exit code> <entry>
  local last; last=$(tail -1 <<<"$1")
  [ "$2" = 1 ] && [[ $last == 'fleet-toolchain-check: left for the owner: '* ]] && grep -qF -- "$3" <<<"$last"
}
# 2586: a deferred upgrade is named on the closing line and exits 0
deferred_has() { # <output> <exit code> <entry>
  local last; last=$(tail -1 <<<"$1")
  [ "$2" = 0 ] && [[ $last == 'fleet-toolchain-check: clean, deferred='* ]] && grep -qF -- "$3" <<<"$last"
}
is_clean() { [ "$2" = 0 ] && [ "$(tail -1 <<<"$1")" = 'fleet-toolchain-check: clean' ]; }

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
# Every apply sets the host's node, so each fixture host has an asdf that lists the versions the tests use
fake_asdf() { printf '#!/usr/bin/env bash\n[ "${1:-}" != list ] || printf "  %%s\\n" 24.22.0 24.22.1 24.22.2 24.22.3\n' > "$1/asdf"; chmod +x "$1/asdf"; }
fake_asdf "$fake_bin"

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
# These runs and the 842 ones take the non Intel brew path whatever machine runs the tests.
printf '#!/usr/bin/env bash\n[ "${1:-}" = -m ] && { echo arm64; exit 0; }\nexec /usr/bin/uname "$@"\n' > "$fake_bin/uname"; chmod +x "$fake_bin/uname"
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
[ "\$*" = "list --formula bun" ] && exit 1 # no brew bun on these hosts (#2588)
echo "$cli \$*" >> "$apply_log"
EOS
  chmod +x "$fake_bin/$cli"
done
fake_dotfiles="$tmp/fake-dotfiles"
mkdir -p "$fake_dotfiles/script"
cp "$here/fleet-toolchain-check.sh" "$fake_dotfiles/script/"
mkdir -p "$fake_dotfiles/script/lib"
cp "$here/lib/find-orca-dir.sh" "$here/lib/app-path.sh" "$here/lib/orca-daemon.sh" "$fake_dotfiles/script/lib/"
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
peer_bin="$tmp/peer-bin"; mkdir -p "$peer_bin"; cp "$fake_bin/uname" "$peer_bin/uname"
peer_log="$tmp/peer-apply.log"; : > "$peer_log"; : > "$apply_log"
for cli in brew bun claude agent agy orca curl; do
  cat > "$peer_bin/$cli" <<EOS
#!/usr/bin/env bash
[ "\${1:-}" = "--version" ] && { echo "1.0.0"; exit 0; }
[ "\$*" = "list --formula bun" ] && exit 1 # no brew bun on these hosts (#2588)
echo "$cli \$*" >> "$peer_log"
[ "$cli" = curl ] && echo 'echo "bun-install \$*" >> "$peer_log"'
exit 0
EOS
  chmod +x "$peer_bin/$cli"
done
printf '#!/usr/bin/env bash\necho "jq-1.7.1-apple"\n' > "$peer_bin/jq"; chmod +x "$peer_bin/jq"
fake_asdf "$peer_bin"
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

# 2431: host_caps 0 (a DB only host) does not fail a missing E2E_SHARD. Any other cap still does.
printf '%s\n' '{"host_caps":{"Worker-A":0,"coord-a":2}}' >"$tmp/state/fleet-config.json"
cap_out=$(FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"e2e_shard\": \"missing\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"e2e_shard\": \"missing\"}
}" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1); cap_rc=$?
rm -f "$tmp/state/fleet-config.json"
check "2431 host_caps 0 does not name a missing E2E_SHARD" "$(echo "$cap_out" | grep -q 'worker-a runtime.conf has no E2E_SHARD' && echo 1 || echo 0)"
check "2431 a non zero host_caps still fails a missing E2E_SHARD" \
  "$([ "$cap_rc" != 0 ] && echo "$cap_out" | grep -q 'coord-a runtime.conf has no E2E_SHARD'; echo $?)"

# 2866: a head checks host without the browser its project pins fails the check, unless browser_hosts leaves it out
browser_run() { # <worker-a browser lines, JSON> [fleet-config JSON]
  [ -z "${2:-}" ] || printf '%s\n' "$2" >"$tmp/state/fleet-config.json"
  br_out=$(FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"browser_lines\": [\"playwright_browser ok chromium-1260 /w/app/_checks/web\"]},
    \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"browser_lines\": $1}
  }" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1); br_rc=$?
  rm -f "$tmp/state/fleet-config.json"
}
br_missing='["playwright_browser ok chromium-1260 /w/one/_checks", "playwright_browser missing chromium-1260 /w/two/_checks/web"]'
browser_run "$br_missing"
check "2866 a missing browser names host, revision, folder and fix" \
  "$(grep -qF 'worker-a has no Playwright chromium-1260 for /w/two/_checks/web; on that host run: cd /w/two/_checks/web && bunx playwright install chromium' <<<"$br_out"; echo $?)"
check "2866 a missing browser fails the check" "$([ "$br_rc" = 1 ]; echo $?)"
check "2866 an installed browser is quiet" "$([ "$(grep -c Playwright <<<"$br_out")" = 1 ]; echo $?)"
browser_run '["playwright_browser unreadable - /w/two/_checks/web"]'
check "2866 an unreadable browser fails the check" "$([ "$br_rc" = 1 ] && grep -q 'worker-a Playwright browser unreadable for /w/two/_checks/web' <<<"$br_out"; echo $?)"
browser_run "$br_missing" '{"browser_hosts":["coord-a"]}'
check "2866 a host left out of browser_hosts does not fail" "$([ "$br_rc" = 0 ] && ! grep -q 'worker-a has no Playwright' <<<"$br_out"; echo $?)"
browser_run "$br_missing" '{"browser_hosts":["Worker-A"]}'
check "2866 a host listed in browser_hosts fails" "$([ "$br_rc" = 1 ]; echo $?)"

# 2866: the real probe, over the ssh path, on checkouts with and without the browser
br_ws="$tmp/br-ws"; br_bin="$tmp/br-bin"
mkdir -p "$br_bin" "$br_ws/no-playwright/_checks/web"
for d in has/_checks/web lacks/_checks broken/_checks not-checks/other; do
  mkdir -p "$br_ws/$d/node_modules/playwright"; echo '{}' >"$br_ws/$d/node_modules/playwright/package.json"
done
cat >"$br_bin/bun" <<'EOS'
#!/bin/sh
[ "$1" = -e ] || { echo 1.4.4; exit 0; }
# A head checks step runs without this variable, so the probe must too
[ -z "${PLAYWRIGHT_BROWSERS_PATH:-}" ] || { echo "ok chromium-999"; exit 0; }
case "$PWD" in */has/*) echo "ok chromium-1260" ;; */lacks/*) echo "missing chromium-1260" ;; *) exit 1 ;; esac
EOS
printf '#!/usr/bin/env bash\nshift 5\nbash -c "$1"\n' >"$tmp/br-ssh"
chmod +x "$br_bin/bun" "$tmp/br-ssh"
br_real() { # <ssh stub>
  PLAYWRIGHT_BROWSERS_PATH=/elsewhere FLEET_DRIFT_WORKSPACES="$br_ws" FLEET_TOOLCHAIN_PATH="$br_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_RUN="$1" \
    FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
    "$here/fleet-toolchain-check.sh" 2>&1 | grep -E "Playwright|unreachable"
}
br_want="fleet-toolchain-check: worker-a Playwright browser unreadable for $br_ws/broken/_checks
fleet-toolchain-check: worker-a has no Playwright chromium-1260 for $br_ws/lacks/_checks; on that host run: cd $br_ws/lacks/_checks && bunx playwright install chromium"
check "2866 the probe reads each head checks checkout with Playwright" "$([ "$(br_real "$tmp/br-ssh")" = "$br_want" ]; echo $?)"
if command -v zsh >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nshift 5\n%s -f -c "$1"\n' "$(command -v zsh)" >"$tmp/br-zsh"; chmod +x "$tmp/br-zsh"
  check "2866 the probe reads the same under zsh" "$([ "$(br_real "$tmp/br-zsh")" = "$br_want" ]; echo $?)"
  rm -rf "$br_ws"; mkdir -p "$br_ws"
  check "2866 a host with no head checks checkout is quiet under zsh" "$([ -z "$(br_real "$tmp/br-zsh")" ]; echo $?)"
fi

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
printf '#!/usr/bin/env bash\necho "asdf $*" >> %q\nif [ "${1:-}" = list ]; then echo "  24.22.2"; cat %q 2>/dev/null; elif [ "${1:-}" = install ]; then echo "  $3" >> %q; fi\nexit 0\n' \
  "$apply_log" "$node_home/installed" "$node_home/installed" > "$node_bin/asdf"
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
: > "$apply_log"; printf 'nodejs 24.22.3\n' > "$node_home/.tool-versions"
node_peer_apply 24.22.3 24.22.3
check "1142 peer level with the coordinator installs no node" \
  "$(grep -q '^asdf install' "$apply_log" && echo 1 || echo 0)"
check "1142 peer level with the coordinator keeps its node line" "$(grep -qx 'nodejs 24.22.3' "$node_home/.tool-versions"; echo $?)"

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


# 2430: Orca daemon hygiene. Each case builds a fixture host under $FX; ps, launchctl and kill are stubs
# that read and change files there, so a delete, bootout or signal shows in the next reading.
export FX="$tmp/fx"
hy="$tmp/hy-bin"; mkdir -p "$hy"
for spec in "git:git version 2.56.0" "gh:gh version 2.103.3" "jq:jq-1.8.2" "python3:Python 3.15.2" "bun:1.4.4" "node:v24.22.1" \
  "orca:1.4.253" "claude:2.1.319 (Claude Code)" "agent:2026.11.05-86047df" "agy:1.5.3" "grok:0.1.0" "brew:Homebrew 4.0.0" "shellcheck:version 0.11.0"; do
  make_tool "$hy" "${spec%%:*}" "${spec#*:}"
done
cp "$fake_bin/hostname" "$hy/hostname"
fake_asdf "$hy"
# No bun formula from brew on this fixture host (#2588): the apply reads it as nothing to remove
printf '#!/usr/bin/env bash\n[ "$*" = "list --formula bun" ] && exit 1\nif [ "${1:-}" = --version ]; then echo "Homebrew 4.0.0"; exit 0; fi\nexit 0\n' > "$hy/brew"
chmod +x "$hy/brew"
cat > "$hy/ps" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *pid=,ppid=,args=*)
    [ -e "$FX/ps-exit1" ] && exit 1
    case "$*" in *-ww*) cat "$FX/ps" ;; *) cut -c1-60 "$FX/ps" ;; esac ;;
  *ppid=*) echo 1 ;;
  *) echo bash ;;
esac
EOS
cat > "$hy/launchctl" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$FX/launchctl.log"
drop() { awk -v l="$1" '$3 != l' "$FX/lc" > "$FX/lc.new" && mv "$FX/lc.new" "$FX/lc"; }
case "$1" in
  list) [ -e "$FX/lc-exit1" ] && exit 1; cat "$FX/lc" ;;
  bootout) [ -e "$FX/bootout-fails" ] && exit 1; [ -e "$FX/bootout-noop" ] || drop "${2##*/}" ;;
  remove) [ -e "$FX/bootout-fails" ] && exit 1; [ -e "$FX/bootout-noop" ] || drop "$2" ;;
esac
exit 0
EOS
cat > "$hy/kill" <<'EOS'
#!/usr/bin/env bash
echo "kill $*" >> "$FX/events"
pid=${*: -1}
grep -qx "$pid" "$FX/survivors" 2>/dev/null || { awk -v p="$pid" '$1 != p' "$FX/ps" > "$FX/ps.new" && mv "$FX/ps.new" "$FX/ps"; }
[ ! -e "$FX/respawn" ] || { rm "$FX/respawn"; printf '  900     1 %s/daemon-host/macos/terminal-host-new/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents\n' "$FLEET_ORCA_SUPPORT_DIR" >> "$FX/ps"; }
[ ! -e "$FX/ps-dies-on-kill" ] || touch "$FX/ps-exit1"
exit 0
EOS
cat > "$hy/pkill" <<'EOS'
#!/usr/bin/env bash
echo pkill >> "$FX/events"
[ -e "$FX/app-survives" ] || { grep -v '/Orca.app/Contents/MacOS/' "$FX/ps" > "$FX/ps.new"; mv "$FX/ps.new" "$FX/ps"; }
exit 0
EOS
cat > "$hy/open" <<'EOS'
#!/usr/bin/env bash
echo "open $(cat "$FX/apps/Orca.app/Contents/version")" >> "$FX/events"
EOS
cat > "$hy/curl" <<'EOS'
#!/usr/bin/env bash
echo curl >> "$FX/events"
[ ! -e "$FX/busy-on-download" ] || echo "  300   202 vim notes.txt" >> "$FX/ps"
while [ $# -gt 0 ]; do [ "$1" = -o ] && { echo zip > "$2"; shift; }; shift; done
EOS
cat > "$hy/ditto" <<'EOS'
#!/usr/bin/env bash
mkdir -p "${*: -1}/Orca.app/Contents" && echo new > "${*: -1}/Orca.app/Contents/version"
EOS
cat > "$hy/uname" <<'EOS'
#!/usr/bin/env bash
case "${1:-}" in -m) echo arm64 ;; *) echo "${FLEET_PROBE_OS:-Darwin}" ;; esac
EOS
cat > "$hy/rm" <<'EOS'
#!/usr/bin/env bash
if [ -n "${RM_FAIL:-}" ]; then case "${*: -1}" in *"$RM_FAIL") exit 1 ;; esac; fi
exec /bin/rm "$@"
EOS
printf '#!/usr/bin/env bash\nexit 0\n' > "$hy/sleep"
chmod +x "$hy"/*

S="$FX/support"
D="$S/daemon-host/macos"
agents_cmd() { echo "$D/$1/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --max-semi-space-size=4 $D/$1/entry.js --socket $S/daemon/daemon-v74.sock"; }
host_cmd() { echo "$D/$1/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen $S/daemon/pty-host-v1.sock"; }
row() { printf '%5s %5s %s\n' "$1" "$2" "$3" >> "$FX/ps"; }
login_cmd='/usr/bin/login -flpq me /bin/bash --noprofile --norc -p -c export SHELL="$1"; shift; exec -l -- "$@" orca-tcc-login /bin/zsh /bin/zsh -l'
# A live v74 daemon pair with one idle terminal, plus a stale v73 job, v73 files and an old unused folder
mac_fixture() {
  /bin/rm -rf "$FX"; mkdir -p "$S/daemon" "$D/terminal-host-live" "$D/terminal-host-old" "$FX/apps/Orca.app/Contents"
  echo old > "$FX/apps/Orca.app/Contents/version"
  local f
  for f in daemon-v74.sock daemon-v74.pid daemon-v73.pid daemon-v73.sock pty-host-v1.sock pty-host-v1.pid; do : > "$S/daemon/$f"; done
  touch -t 202001010000 "$D/terminal-host-live" "$D/terminal-host-old"
  : > "$FX/ps"; : > "$FX/events"
  row 1 0 /sbin/launchd
  row 100 1 "$(agents_cmd terminal-host-live)"
  row 101 100 "$(host_cmd terminal-host-live)"
  row 201 101 "$login_cmd"
  row 202 201 "-/bin/zsh -l"
  printf '%s\n' 'PID Status Label' '100 0 com.stablyai.orca.terminal.abc.v74' '- 0 com.stablyai.orca.terminal.abc.v73' \
    '- 0 com.stablyai.orca.ShipIt' '- 0 application.com.stablyai.orca.1.2' > "$FX/lc"
}
linux_fixture() { # releases 0.0 (dead), 0.1 (previous) and 0.2 (active), Orca stopped
  /bin/rm -rf "$FX"; mkdir -p "$FX/remote/orcad-0.0" "$FX/remote/orcad-0.1" "$FX/remote/orcad-0.2"
  printf '{"active":"0.2","previous":"0.1"}\n' > "$FX/remote/orcad-active.json"
  : > "$FX/ps"; : > "$FX/events"
  row 1 0 /sbin/init
}
files() { (cd "$FX" && find support remote apps -print 2>/dev/null | sort); }

printf '%s\n' '{"hosts":[],"repos":[]}' > "$tmp/fleet-hy.json"
hy_run() { # <os> <coordinator orca version> [flags...]: run the check on the local fixture host
  local os=$1 ver=$2 versions=''; shift 2
  [ "$ver" = probe ] || versions="{\"coord-a\": {$base_tools, \"orca\": \"$ver\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}"
  PATH="$hy:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$hy:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$hy" FLEET_ORCA_APP="$FX/apps/Orca.app" \
    FLEET_PROBE_OS="$os" FLEET_ORCA_SUPPORT_DIR="$S" FLEET_ORCA_REMOTE_DIR="$FX/remote" \
    FLEET_PROBE_PS_CMD="${HY_PS:-$hy/ps}" FLEET_PROBE_LAUNCHCTL_CMD="${HY_LC:-$hy/launchctl}" FLEET_PROBE_KILL_CMD="$hy/kill" \
    DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-hy.json" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 \
    FLEET_TOOLCHAIN_VERSIONS="$versions" FLEET_TOOLCHAIN_VERSIONS_AFTER="${versions/1.4.250/1.4.253}" \
    "$fake_dotfiles/script/fleet-toolchain-check.sh" "$@" 2>&1
}
cp "$here/fleet-toolchain-check.sh" "$fake_dotfiles/script/"
cp "$here/lib/toolchain-probe.sh" "$fake_dotfiles/script/lib/"
entry() { # <report|prune|apply|orca_mac> [os]
  case "$1" in
    report) hy_run "${2:-Darwin}" probe ;;
    prune) hy_run "${2:-Darwin}" 1.4.253 --prune-orca-stale ;;
    apply) hy_run "${2:-Darwin}" 1.4.253 --apply ;;
    orca_mac) hy_run Darwin 1.4.250 --apply ;;
  esac
}

# Baseline: on a healthy fixture every entry point exits 0, so a non-zero exit below comes from the failure
for e in report prune apply orca_mac; do
  mac_fixture
  out=$(entry "$e"); rc=$?
  want=0; [ "$e" != orca_mac ] || want=1 # the upgrade stops the daemons, so its prune is skipped and left for the owner
  check "2430 baseline $e exits $want (rc=$rc)" "$([ "$rc" = "$want" ]; echo $?)"
done

fail_case() { # <name> <expected message> <entry...>: non-zero, the message, and every fixture file still there
  local name=$1 want=$2 before out rc e=$3 os=${4:-Darwin}
  before=$(files)
  out=$(entry "$e" "$os"); rc=$?
  check "$name $e: exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
  check "$name $e: names the failure" "$(grep -qF "$want" <<<"$out"; echo $?)"
  check "$name $e: deletes nothing" "$([ "$(files)" = "$before" ] && ! grep -q 'orca pruned' <<<"$out"; echo $?)"
  [ "$e" != orca_mac ] || check "$name $e: never upgrades" "$(! grep -q 'orca upgraded' <<<"$out" && grep -qx old "$FX/apps/Orca.app/Contents/version"; echo $?)"
}
for e in report prune apply orca_mac; do
  mac_fixture; HY_PS="$FX/no-ps" fail_case F1 'ps not found' "$e"
  mac_fixture; touch "$FX/ps-exit1"; fail_case F2 'ps failed' "$e"
  mac_fixture; : > "$FX/ps"; fail_case F3 'ps printed nothing' "$e"
  mac_fixture; echo '  999     7 /usr/sbin/sshd' > "$FX/ps"; fail_case F4 'no PID 1 row' "$e"
  mac_fixture; HY_LC="$FX/no-launchctl" fail_case F5 'launchctl not found' "$e"
  mac_fixture; touch "$FX/lc-exit1"; fail_case F6 'launchctl list failed' "$e"
done

mac_fixture; touch "$FX/bootout-fails"; fail_case F7 'could not remove launchd job com.stablyai.orca.terminal.abc.v73' prune
mac_fixture; touch "$FX/bootout-noop"; fail_case F8 'could not remove launchd job com.stablyai.orca.terminal.abc.v73' prune
no_stale_job() { grep -v 'v73' "$FX/lc" > "$FX/lc.new"; mv "$FX/lc.new" "$FX/lc"; } # the job is pruned first, so drop it here
mac_fixture; no_stale_job; RM_FAIL=daemon-v73.pid; export RM_FAIL
fail_case 'F9 file' 'could not remove daemon file daemon-v73.pid' prune
mac_fixture; no_stale_job; /bin/rm "$S/daemon/daemon-v73.pid" "$S/daemon/daemon-v73.sock"; RM_FAIL=terminal-host-old
fail_case 'F9 folder' 'could not remove folder terminal-host-old' prune
unset RM_FAIL
for e in report prune; do
  linux_fixture; /bin/rm "$FX/remote/orcad-active.json"; fail_case 'F10 missing' 'orcad-active.json is missing' "$e" Linux
  linux_fixture; echo '{broken' > "$FX/remote/orcad-active.json"; fail_case 'F10 broken' 'orcad-active.json is broken' "$e" Linux
done

# F11 to F14: the upgrade never replaces Orca.app while an Orca process is alive or unreadable
upgrade_fails() { # <name> <expected message>
  local out rc
  row 90 1 "$FX/apps/Orca.app/Contents/MacOS/Orca"
  out=$(entry orca_mac); rc=$?
  check "$1: exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
  check "$1: names it" "$(grep -qF "orca upgrade 1.4.253 failed: $2" <<<"$out"; echo $?)"
  check "$1: keeps the old Orca.app" "$(grep -qx old "$FX/apps/Orca.app/Contents/version" && ! grep -q 'orca upgraded' <<<"$out"; echo $?)"
  check "$1: reopens the old Orca" "$(grep -qx 'open old' "$FX/events"; echo $?)"
  check "$1: runs no prune" "$([ -e "$S/daemon/daemon-v73.sock" ] && ! grep -qE 'orca (pruned|prune)' <<<"$out"; echo $?)"
}
mac_fixture; echo 100 > "$FX/survivors"; upgrade_fails 'F11 Orca Agents survives' 'Orca daemons still alive, PIDs: 100'
mac_fixture; echo 101 > "$FX/survivors"; upgrade_fails 'F11 pty host survives' 'Orca daemons still alive, PIDs: 101'
mac_fixture; touch "$FX/respawn"; upgrade_fails 'F12 new daemon PID' 'Orca daemons still alive, PIDs: 900'
mac_fixture; touch "$FX/ps-dies-on-kill"; upgrade_fails 'F13 reading fails after the wait' 'cannot read Orca daemons after stopping them: ps failed'
mac_fixture; touch "$FX/app-survives"; upgrade_fails 'F14 Orca.app survives' 'Orca is still running after 30 seconds, PIDs: 90'
check "F14: no daemon is signalled while Orca runs" "$(! grep -q '^kill' "$FX/events"; echo $?)"

mac_fixture; row 400 1 "/usr/bin/node --a-very-long-option-that-pushes-the-name-past-the-cut $D/terminal-host-old/x.js"
out=$(entry prune)
check "K1 a folder only a -ww reading shows in use is kept" "$([ -d "$D/terminal-host-old" ]; echo $?)"

linux_fixture; out=$(entry prune Linux); rc=$?
check "K2 stopped Linux keeps active and previous and deletes the older release" \
  "$([ "$rc" = 0 ] && [ -d "$FX/remote/orcad-0.2" ] && [ -d "$FX/remote/orcad-0.1" ] && [ ! -e "$FX/remote/orcad-0.0" ]; echo $?)"
linux_fixture; row 50 1 "/x/node $FX/remote/orcad-0.0/daemon-entry.js"; entry prune Linux >/dev/null
check "K2 a release a process runs from is kept" "$([ -d "$FX/remote/orcad-0.0" ]; echo $?)"

# 2473: a folder named orcad-* that is not a release (Orca's rollback snapshots) is never reported as unused or deleted,
# and prune says why it kept it; real unused releases are still pruned
linux_fixture; mkdir -p "$FX/remote/orcad-state-snapshots/pre-0.2"
out=$(entry report Linux)
check "2473 T15 report names the unused release and not the non-release folder" \
  "$(grep -q 'orca_unused_orcad orcad-0.0' <<<"$out" && ! grep -q 'orca_unused_orcad orcad-state-snapshots' <<<"$out"; echo $?)"
out=$(entry prune Linux); rc=$?
check "2473 T15 prune keeps the non-release folder, says why, and removes the unused release" \
  "$(is_clean "$out" "$rc" && [ -d "$FX/remote/orcad-state-snapshots/pre-0.2" ] && [ ! -e "$FX/remote/orcad-0.0" ] && grep -q 'orca kept folder orcad-state-snapshots, it is not an Orca release' <<<"$out"; echo $?)"

mac_fixture; grep -v 'Contents/MacOS/Orca Agents --' "$FX/ps" > "$FX/ps.new"; mv "$FX/ps.new" "$FX/ps"
before=$(files); out=$(entry prune); rc=$?
check "K3 no live Orca Agents: skip line, exit 1" \
  "$([ "$rc" = 1 ] && grep -q 'coord-a prune: orca prune skipped, no live Orca Agents daemon' <<<"$out"; echo $?)"
check "K3 no live Orca Agents: nothing deleted" "$([ "$(files)" = "$before" ] && ! grep -qE '^(bootout|remove)' "$FX/launchctl.log"; echo $?)"
check "2473 T13 row 16: a skipped prune is in the closing line" \
  "$(left_has "$out" "$rc" 'coord-a orca prune skipped, no live Orca Agents daemon'; echo $?)"
mac_fixture; touch "$FX/ps-exit1"; out=$(entry prune); rc=$?
check "2473 row 14: a failed Orca probe during prune is in the closing line" \
  "$(left_has "$out" "$rc" 'coord-a prune: orca prune: nothing deleted, orca_probe_error ps failed'; echo $?)"
mac_fixture; touch "$FX/bootout-fails"; out=$(entry prune); rc=$?
check "2473 row 15: an item prune cannot remove is in the closing line" \
  "$(left_has "$out" "$rc" 'coord-a prune: orca prune: could not remove launchd job'; echo $?)"

# Intel brew: only a bottle for this exact macOS (or "all") counts, for the formula and every dependency brew would
# install or upgrade. Anything else compiles from source, so it is skipped.
intel_bin="$tmp/intel-bin"; intel_log="$tmp/intel-brew.log"; mkdir -p "$intel_bin"
cat > "$intel_bin/uname" <<'EOS'
#!/usr/bin/env bash
case "${1:-}" in -m) echo x86_64 ;; *) echo Darwin ;; esac
EOS
printf '#!/usr/bin/env bash\necho "${FAKE_MACOS:-13.7.8}"\n' > "$intel_bin/sw_vers"
ln -s "$(PATH=/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin command -v jq)" "$intel_bin/jq"
# git: ventura bottle, deps current or bottled. gh: sonoma only (newer than the host). jq: ventura bottle, but its
# outdated dependency has none. shellcheck: "all".
cat > "$intel_bin/brew" <<EOS
#!/usr/bin/env bash
echo "brew \$*" >> "$intel_log"
f() { # <name> <bottle tag> <outdated> <installed count>
  inst='[]'; [ "\$4" = 0 ] || inst='[{}]'
  old=\$3
  [ -z "\${FAKE_CURRENT:-}" ] || { old=false; inst='[{}]'; }
  printf '{"name":"%s","outdated":%s,"installed":%s,"bottle":{"stable":{"files":{"%s":{}}}}}' "\$1" "\$old" "\$inst" "\$2"
}
case "\${1:-}" in
  deps) case "\$2" in git) printf 'okdep\ncurrentdep\n' ;; jq) echo sourcedep ;; esac ;;
  info)
    shift; sep=; printf '{"formulae":['
    for name in "\$@"; do
      case "\$name" in
        --*) continue ;;
        git|jq) row=\$(f "\$name" ventura true 1) ;;
        gh) row=\$(f gh sonoma true 1) ;;
        shellcheck) row=\$(f shellcheck all true 1) ;;
        okdep) row=\$(f okdep ventura false 0) ;;
        currentdep) row=\$(f currentdep sonoma false 1) ;;
        sourcedep) row=\$(f sourcedep sonoma true 1) ;;
      esac
      printf '%s%s' "\$sep" "\$row"; sep=,
    done
    printf ']}\n' ;;
  upgrade) echo "env dependents=\${HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK:-unset} auto=\${HOMEBREW_NO_AUTO_UPDATE:-unset} fallback_off=\${HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK:-unset}" >> "$intel_log" ;;
esac
exit 0
EOS
chmod +x "$intel_bin/uname" "$intel_bin/sw_vers" "$intel_bin/brew"
cp "$here/fleet-toolchain-check.sh" "$fake_dotfiles/script/"
intel_apply() { # <macOS version>
  : > "$intel_log"
  FAKE_MACOS=$1 \
  PATH="$intel_bin:$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$intel_bin:$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  DOTFILES_DIR="$fake_dotfiles" \
  FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
    "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply 2>&1
}
intel_out=$(intel_apply 13.7.8)
check "x86_64 upgrades a formula bottled for this macOS, dependencies included" "$(grep -qx 'brew upgrade git' "$intel_log"; echo $?)"
check "x86_64 upgrades a formula with an all bottle" "$(grep -qx 'brew upgrade shellcheck' "$intel_log"; echo $?)"
check "x86_64 skips a bottle for a newer macOS only" "$(grep -qx 'brew upgrade gh' "$intel_log" && echo 1 || echo 0)"
check "x86_64 says which bottle is missing" "$(grep -q 'gh: no ventura bottle for gh, not building from source' <<<"$intel_out"; echo $?)"
intel_out=$(intel_apply 13.7.8); intel_rc=$?
check "2473 row 11: a brew skip is in the closing line" \
  "$(left_has "$intel_out" "$intel_rc" 'coord-a gh not upgraded: no ventura bottle for gh'; echo $?)"
check "x86_64 skips a formula whose outdated dependency has no bottle" "$(grep -qx 'brew upgrade jq' "$intel_log" && echo 1 || echo 0)"
check "x86_64 names the unbottled dependency" "$(grep -q 'jq: no ventura bottle for sourcedep' <<<"$intel_out"; echo $?)"
check "x86_64 upgrade leaves installed dependents alone, does not refresh formulae mid check, and forbids a source fallback" \
  "$(grep -qx 'env dependents=1 auto=1 fallback_off=1' "$intel_log"; echo $?)"
check "x86_64 refreshes formula data before it checks bottles" "$([ "$(grep -m1 -E '^brew (update|info)' "$intel_log")" = 'brew update' ]; echo $?)"
intel_out=$(FAKE_CURRENT=1 intel_apply 13.7.8)
check "x86_64 with nothing outdated upgrades nothing and prints no skip line" \
  "$(! grep -q '^brew upgrade' "$intel_log" && ! grep -q 'not building from source' <<<"$intel_out"; echo $?)"
intel_out=$(intel_apply 99.0)
check "x86_64 on an unknown macOS upgrades nothing and says so" \
  "$(! grep -q '^brew upgrade' "$intel_log" && grep -q 'unknown macOS version' <<<"$intel_out"; echo $?)"

# Idle web/.next and marketing/.next go when no next process is running, and stay when one is.
next_root="$tmp/next-root/orca/workspaces/app/web"
market_root="$tmp/next-root/orca/workspaces/app/marketing"
mkdir -p "$next_root/.next/cache" "$market_root/.next" "$tmp/next-root/orca/workspaces/app/other/.next"
echo stale > "$next_root/.next/cache/x"; chmod 500 "$next_root/.next" "$next_root/.next/cache"
echo stale > "$market_root/.next/page"
echo keep > "$tmp/next-root/orca/workspaces/app/other/.next/keep"
# The fake replaces ps itself, so the real matcher runs on its output.
next_ps() { # <ps output line>
  printf '#!/usr/bin/env bash\ncat <<"LINES"\n%s\nLINES\n' "$1" > "$tmp/next-ps"; chmod +x "$tmp/next-ps"
}
# /bin/bash is 3.2 on macOS, the oldest shell the prune has to run under.
next_prune() { WRAP_UP_NEXT_PS="$tmp/next-ps" /bin/bash "$here/wrap-up-fleet.sh" "$1" "$tmp/next-root/orca/workspaces"; }
for line in 'next-server (v15.1.0)' 'node /x/web/node_modules/.bin/next dev' '/usr/local/bin/node --max-old-space-size=4096 /x/node_modules/next/dist/bin/next build' \
  'next start -p 3000' 'bun --bun run next dev' 'node /x/node_modules/.bin/next' 'node -r ./trace.js /x/node_modules/.bin/next dev' \
  'node /x/node_modules/next/dist/server/lib/start-server.js' \
  'node /Users/foo bar/app/node_modules/.bin/next dev' 'bun /Users/foo bar/app/node_modules/.bin/next dev' \
  '/Users/foo bar/app/node_modules/.bin/next dev' 'node /Users/foo bar/app/node_modules/.bin/next' \
  '/Users/foo bar/.tools/bin/node /Users/foo bar/app/node_modules/next/dist/bin/next build' \
  '/usr/local/bin/node /Users/foo bar/app/node_modules/next/dist/server/lib/start-server.js' \
  'node /x/agent.js -p run node_modules/.bin/next dev' \
  'node /x/web/.next/standalone/server.js' 'node /Users/foo bar/web/.next/standalone/web/server.js' \
  'next dev' 'node .next/standalone/server.js'; do
  next_ps "$line"
  next_prune --apply > "$tmp/next-live.out"
  check "a live next process skips .next prune: $line" "$([ -f "$next_root/.next/cache/x" ] && grep -q 'skip .next prune: a next process is running' "$tmp/next-live.out"; echo $?)"
done
for line in 'git commit -m fix the next build' 'claude -p then run next dev and report' 'ugrep -G -i next' 'vim /x/docs/next' 'node /x/server.js --name next start' \
  'git commit -m "fix next thing"' 'git commit -m "bump node_modules/.bin/next"' 'node /Users/foo bar/server.js next' \
  'vim /Users/foo bar/app/node_modules/.bin/next.md'; do
  next_ps "$line"
  next_prune --dry-run > "$tmp/next-prose.out"
  check "an unrelated command with the word next does not block: $line" "$(grep -q 'Remove next cache' "$tmp/next-prose.out"; echo $?)"
done
printf '#!/usr/bin/env bash\necho "node /x/other.js"\nexit 1\n' > "$tmp/next-ps"
next_prune --apply > "$tmp/next-psfail.out"; psfail_rc=$?
check "a failing ps skips the prune" "$([ "$psfail_rc" = 0 ] && [ -f "$next_root/.next/cache/x" ] && grep -q 'skip .next prune: could not list processes' "$tmp/next-psfail.out"; echo $?)"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/next-ps"
next_prune --apply > "$tmp/next-psempty.out"
check "an empty ps list skips the prune" "$([ -f "$next_root/.next/cache/x" ] && grep -q 'could not list processes' "$tmp/next-psempty.out"; echo $?)"
next_ps '/sbin/launchd'
chmod 500 "$market_root"
next_prune --apply > "$tmp/next-rmfail.out"; rmfail_rc=$?
chmod 700 "$market_root"
check "one failed delete is logged and the rest still go" "$([ "$rmfail_rc" = 0 ] && [ -d "$market_root/.next" ] && [ ! -e "$next_root/.next" ] && grep -q 'Could not remove next cache' "$tmp/next-rmfail.out"; echo $?)"
next_prune --apply > "$tmp/next-idle.out"; idle_rc=$?
check "idle host exits 0" "$([ "$idle_rc" = 0 ]; echo $?)"
check "idle host removes web/.next and marketing/.next" "$([ ! -e "$next_root/.next" ] && [ ! -e "$market_root/.next" ]; echo $?)"
check "idle host leaves a .next that is not web or marketing" "$([ -f "$tmp/next-root/orca/workspaces/app/other/.next/keep" ]; echo $?)"
mkdir -p "$next_root/.next"; echo again > "$next_root/.next/x"
next_prune --dry-run > "$tmp/next-dry.out"
check "dry run lists the cache and deletes nothing" "$([ -f "$next_root/.next/x" ] && grep -q 'Remove next cache' "$tmp/next-dry.out"; echo $?)"

# ps shows a standalone server as plain "node server.js", so only its open directory gives it away.
mkdir -p "$next_root/.next/standalone" "$market_root/.next"
next_ps 'node server.js'
(cd "$next_root/.next/standalone" && exec sleep 60) & standalone_pid=$!
sleep 1
next_prune --apply > "$tmp/next-cwd.out"; cwd_rc=$?
kill "$standalone_pid"; wait "$standalone_pid" 2>/dev/null
check "node server.js running inside .next/standalone keeps that cache" "$([ "$cwd_rc" = 0 ] && [ -f "$next_root/.next/x" ] && grep -q "skip next cache .*/web/.next: a process is using it" "$tmp/next-cwd.out"; echo $?)"
check "and an unused cache beside it still goes" "$([ ! -e "$market_root/.next" ]; echo $?)"
WRAP_UP_NEXT_LSOF="$tmp/no-such-lsof" next_prune --apply > "$tmp/next-nolsof.out"; nolsof_rc=$?
check "a missing lsof skips the prune" "$([ "$nolsof_rc" = 0 ] && [ -f "$next_root/.next/x" ] && grep -q 'skip .next prune: lsof is not available' "$tmp/next-nolsof.out"; echo $?)"
for body in 'echo "lsof: boom" >&2; exit 1' 'exit 2'; do
  printf '#!/usr/bin/env bash\n%s\n' "$body" > "$tmp/bad-lsof"; chmod +x "$tmp/bad-lsof"
  WRAP_UP_NEXT_LSOF="$tmp/bad-lsof" next_prune --apply > "$tmp/next-badlsof.out"; badlsof_rc=$?
  check "a failing lsof keeps the cache: $body" "$([ "$badlsof_rc" = 0 ] && [ -f "$next_root/.next/x" ] && grep -q 'lsof failed' "$tmp/next-badlsof.out"; echo $?)"
done

mac_fixture; mkdir "$D/terminal-host-fresh"; entry prune >/dev/null
check "K4 an unused folder changed in the last hour is kept, an older one deleted" \
  "$([ -d "$D/terminal-host-fresh" ] && [ ! -e "$D/terminal-host-old" ]; echo $?)"

mac_fixture; out=$(entry prune); rc=$?
check "K5 live v74 files and pty-host-v1 files stay" \
  "$([ -e "$S/daemon/daemon-v74.sock" ] && [ -e "$S/daemon/daemon-v74.pid" ] && [ -e "$S/daemon/pty-host-v1.sock" ] && [ -e "$S/daemon/pty-host-v1.pid" ] && [ -d "$D/terminal-host-live" ]; echo $?)"
check "K5 the live job and ShipIt are never touched" \
  "$(grep -q 'terminal.abc.v74' "$FX/lc" && grep -q ShipIt "$FX/lc" && grep -q application.com "$FX/lc" && ! grep -E '^(bootout|remove)' "$FX/launchctl.log" | grep -qE 'v74|ShipIt|application'; echo $?)"
check "K11 stale job, files and folder are pruned and printed" \
  "$([ "$rc" = 0 ] && grep -q 'orca pruned launchd job com.stablyai.orca.terminal.abc.v73' <<<"$out" && grep -q 'orca pruned daemon file daemon-v73.sock' <<<"$out" && grep -q 'orca pruned folder terminal-host-old' <<<"$out" && ! grep -q v73 "$FX/lc" && [ ! -e "$S/daemon/daemon-v73.sock" ] && [ ! -e "$D/terminal-host-old" ]; echo $?)"
out=$(entry prune); rc=$?
check "K11 a second run finds nothing and exits 0" "$([ "$rc" = 0 ] && [ "$out" = 'fleet-toolchain-check: clean' ]; echo $?)"

mac_fixture; row 500 1 "$(host_cmd terminal-host-other)"
out=$(entry report)
check "K6 a second, mismatched pty host is reported with its PID" \
  "$(grep -q 'coord-a orca_daemon_mismatch terminal-host-other terminal-host-live 500\. Quitting and reopening Orca does not clear it.*kill 500' <<<"$out"; echo $?)"
check "K6 the matched pty host is not reported" "$(! grep -q 'mismatch terminal-host-live' <<<"$out"; echo $?)"

mac_fixture; row 300 202 "vim notes.txt"; out=$(entry orca_mac); rc=$?
check "K7 a busy terminal skips the upgrade, listed as deferred, exit 0 (2586)" \
  "$([ "$rc" = 0 ] && [[ $(tail -1 <<<"$out") == *'deferred='*'coord-a orca upgrade skipped, live terminals: vim'* ]] && grep -q 'coord-a apply: orca upgrade skipped, live terminals: vim$' <<<"$out" && ! grep -q 'orca upgraded' <<<"$out"; echo $?)"
check "K7 a busy terminal downloads nothing" "$(! grep -qE '^(curl|pkill|kill)' "$FX/events"; echo $?)"
mac_fixture; row 300 101 "/bin/bash -c ./long-job.sh"; out=$(entry orca_mac)
check "K7 a shell running a script is busy" "$(grep -q 'live terminals: bash' <<<"$out"; echo $?)"

mac_fixture; row 90 1 "$FX/apps/Orca.app/Contents/MacOS/Orca"; out=$(entry orca_mac); rc=$?
check "K8 a bare login and shell still upgrades, and the skipped prune is left for the owner" \
  "$([ "$rc" = 1 ] && left_has "$out" "$rc" 'coord-a orca prune skipped' && grep -q 'coord-a apply: orca upgraded to 1.4.253' <<<"$out"; echo $?)"
check "K10 quit, stop both daemons, then replace and reopen" \
  "$([ "$(tr '\n' ';' < "$FX/events")" = 'curl;pkill;kill -TERM 100;kill -TERM 101;open new;' ]; echo $?)"

mac_fixture; touch "$FX/busy-on-download"; out=$(entry orca_mac); rc=$?
check "K9 work that starts during the download fails the upgrade" \
  "$([ "$rc" != 0 ] && grep -q 'orca upgrade 1.4.253 failed: live terminals: vim' <<<"$out" && ! grep -q 'orca upgraded' <<<"$out"; echo $?)"
check "K9 Orca is never quit" "$(! grep -qE '^(pkill|kill)' "$FX/events" && grep -qx old "$FX/apps/Orca.app/Contents/version"; echo $?)"

mac_fixture; row 500 1 "$(host_cmd terminal-host-other)"
cat > "$tmp/hy-ssh" <<EOS
#!/usr/bin/env bash
PATH="$hy:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$hy:/usr/bin:/bin" /bin/bash -c "\${*: -1}"
EOS
chmod +x "$tmp/hy-ssh"
hy_env() { env PATH="$hy:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$hy:/usr/bin:/bin" FLEET_PROBE_OS=Darwin FLEET_ORCA_SUPPORT_DIR="$S" \
  FLEET_PROBE_PS_CMD="$hy/ps" FLEET_PROBE_LAUNCHCTL_CMD="$hy/launchctl" "$@"; }
in_place=$(hy_env bash "$fake_dotfiles/script/lib/toolchain-probe.sh" 2>/dev/null | grep '^orca_')
over_ssh=$(hy_env "$tmp/hy-ssh" peer "$(cat "$here/lib/app-path.sh" "$here/lib/orca-daemon.sh" "$here/lib/toolchain-probe.sh")" 2>/dev/null | grep '^orca_')
check "K13 the probe prints the same hygiene lines in place and over ssh" \
  "$([ -n "$in_place" ] && [ "$in_place" = "$over_ssh" ]; echo $?)"
# A Mac peer's login shell is zsh, which reads the libs before the probe switches to sh emulation
if command -v zsh >/dev/null 2>&1; then
  under_zsh=$(hy_env "$(command -v zsh)" -f -c "$(cat "$here/lib/app-path.sh" "$here/lib/orca-daemon.sh" "$here/lib/toolchain-probe.sh")" 2>/dev/null | grep '^orca_')
  check "K13 the ssh payload prints the same lines under zsh" "$([ "$under_zsh" = "$in_place" ]; echo $?)"
fi
# 2473 T1
check "2473 T1 only fail() sets rc=1" \
  "$([ "$(grep -c 'rc=1' "$here/fleet-toolchain-check.sh")" = 1 ] && grep -q '^fail() {.*rc=1; }' "$here/fleet-toolchain-check.sh"; echo $?)"

# The verdict reads the fleet again: the reading before the action is level, the one after is what each case changes
level="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}"
verdict_run() { # <jq filter for the reading after> [jq filter for the reading before]
  local before after
  before=$(jq -c "${2:-.}" <<<"$level"); after=$(jq -c "$1" <<<"$level")
  out=$(PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" DOTFILES_DIR="$fake_dotfiles" \
    FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/ssh" FLEET_TOOLCHAIN_VERSIONS="$before" \
    FLEET_TOOLCHAIN_VERSIONS_AFTER="$after" "$fake_dotfiles/script/fleet-toolchain-check.sh" --prune-orca-stale 2>&1); rc=$?
}
verdict_left() { # <name> <jq filter> <entry>
  verdict_run "$2"
  check "2473 $1" "$(left_has "$out" "$rc" "$3"; echo $?)"
}
verdict_run . '.["worker-a"].node = "24.22.0"'
check "2473 T9 a level reading after the run is clean, whatever the one before said" "$(is_clean "$out" "$rc"; echo $?)"
verdict_run '.["worker-a"].node = "24.22.0" | .["worker-a"].agy = "1.0.0"' '.["worker-a"].claude = "2.1.300"'
check "2473 T10 the closing line names the lag left, and nothing the run cleared" \
  "$(deferred_has "$out" "$rc" 'worker-a node 24.22.0 below coord-a 24.22.1' && deferred_has "$out" "$rc" 'worker-a agy 1.0.0 below coord-a 1.5.3' && ! tail -1 <<<"$out" | grep -q claude; echo $?)"
verdict_left 'row 1: a host that cannot be reached' 'del(.["worker-a"])' 'worker-a unreachable'
cp "$fake_dotfiles/script/lib/toolchain-probe.sh" "$tmp/probe.ok"; echo 'exit 3' > "$fake_dotfiles/script/lib/toolchain-probe.sh"
verdict_left 'row 1: a local probe that fails' 'del(.["coord-a"])' 'coord-a unreachable'
cp "$tmp/probe.ok" "$fake_dotfiles/script/lib/toolchain-probe.sh"
verdict_left 'row 2: no E2E_SHARD' '.["worker-a"].e2e_shard = "missing"' 'worker-a E2E_SHARD missing'
verdict_left 'row 3: a missing tool' 'del(.["worker-a"].gh)' 'worker-a gh missing'
verdict_left 'row 4: an unreadable version' '.["worker-a"].gh = "unreadable"' 'worker-a gh unreadable'
verdict_left 'row 5: the coordinator below latest' '.["coord-a"].orca = "1.4.250"' 'coord-a orca 1.4.250 below latest 1.4.253'
verdict_run '.["worker-a"].bun = "1.4.3"'
check "2586 row 6: a peer below the coordinator is deferred, exit 0" "$(deferred_has "$out" "$rc" 'worker-a bun 1.4.3 below coord-a 1.4.4'; echo $?)"
verdict_run '.["worker-a"].bun = "1.4.3" | del(.["worker-a"].gh)'
check "2586 a real failure beside a lagging peer still exits 1" \
  "$(left_has "$out" "$rc" 'worker-a gh missing' && left_has "$out" "$rc" 'deferred=1 (worker-a bun 1.4.3'; echo $?)"
verdict_left 'row 7: a peer above the coordinator' '.["worker-a"].claude = "2.1.320"' 'worker-a claude 2.1.320 above coord-a 2.1.319'
verdict_left 'T12 row 17: an Orca probe error after the run' '.["coord-a"].orca_lines = ["orca_probe_error ps failed"]' 'coord-a orca_probe_error ps failed'
verdict_left 'row 18: a stale Orca item still there' '.["coord-a"].orca_lines = ["orca_unused_orcad orcad-9"]' 'coord-a orca_unused_orcad orcad-9'
verdict_left 'row 19: an Orca daemon mismatch' '.["coord-a"].orca_lines = ["orca_daemon_mismatch a b 500"]' 'coord-a orca_daemon_mismatch 500'

# row 8: every latest source fails, with no network
mkdir -p "$tmp/offline-bin" "$tmp/offline-home"
printf '#!/usr/bin/env bash\nexit 7\n' > "$tmp/offline-bin/curl"; chmod +x "$tmp/offline-bin/curl"
out=$(HOME="$tmp/offline-home" https_proxy=http://127.0.0.1:9 PATH="$tmp/offline-bin:$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_TOOLCHAIN_LATEST_ORCA='' FLEET_TOOLCHAIN_LATEST_BUN='' FLEET_TOOLCHAIN_LATEST_NODE='' \
  FLEET_TOOLCHAIN_NODE_INDEX="$tmp/no-index.json" FLEET_TOOLCHAIN_VERSIONS="$level" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --prune-orca-stale 2>/dev/null); rc=$?
check "2473 row 8: an unknown latest orca, bun and node are in the closing line" \
  "$(left_has "$out" "$rc" 'latest orca unknown' && left_has "$out" "$rc" 'latest bun unknown' && left_has "$out" "$rc" 'latest node unknown'; echo $?)"

# T2 to T8: two hosts read by the real probe, so each reading follows what the apply wrote. node reports the
# host's ~/.tool-versions, asdf keeps its own list, and bootstrap writes the repo pin there like the real one.
p2="$tmp/pin2"
pin_fixture() { # <coordinator node> <worker node>
  /bin/rm -rf "$p2"
  local h v t
  for h in coord worker; do
    mkdir -p "$p2/$h/bin"
    for t in git gh jq python3 shellcheck bun orca claude agent agy grok hostname; do cp "$hy/$t" "$p2/$h/bin/$t"; done
    printf '#!/usr/bin/env bash\nawk '\''$1 == "nodejs" { print "v" $2 }'\'' "$HOME/.tool-versions"\n' > "$p2/$h/bin/node"
    v=$1; [ "$h" = coord ] || v=$2
    printf 'nodejs %s\n' "$v" > "$p2/$h/.tool-versions"; printf '  %s\n' "$v" > "$p2/$h/installed"
    printf '#!/usr/bin/env bash\nf=%q\ncase "${1:-}" in list) cat "$f" ;; install) [ ! -e "$f.fail" ] || exit 1; [ -e "$f.noop" ] || echo "  $3" >> "$f" ;; esac\nexit 0\n' \
      "$p2/$h/installed" > "$p2/$h/bin/asdf"
    chmod +x "$p2/$h/bin/node" "$p2/$h/bin/asdf"
  done
  printf '#!/usr/bin/env bash\nprintf "nodejs 24.22.0\\n" > "$HOME/.tool-versions"\n' > "$fake_dotfiles/script/bootstrap-asdf-tools.sh"
  printf '#!/usr/bin/env bash\nexport HOME=%q PATH=%q\nFLEET_TOOLCHAIN_PATH=$PATH FLEET_ORCA_APP_BIN=%q /bin/bash -c "${*: -1}"\n' \
    "$p2/worker" "$p2/worker/bin:/usr/bin:/bin" "$p2/worker/bin" > "$p2/ssh"
  chmod +x "$p2/ssh"
}
pin_of() { awk '$1 == "nodejs" { print $2 }' "$p2/$1/.tool-versions"; }
pin_run() { # --apply
  env -u ASDF_DIR HOME="$p2/coord" PATH="$p2/coord/bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$p2/coord/bin:/usr/bin:/bin" \
    FLEET_ORCA_APP_BIN="$p2/coord/bin" DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" \
    FLEET_TOOLCHAIN_RUN="$p2/ssh" FLEET_TOOLCHAIN_VERSIONS='' "$fake_dotfiles/script/fleet-toolchain-check.sh" "$@" 2>&1
}
cp "$fake_dotfiles/script/bootstrap-asdf-tools.sh" "$tmp/bootstrap.log-only"
pin_fixture 24.22.0 24.22.0
pin_run --apply >/dev/null
out=$(pin_run --apply); rc=$?
check "2473 T2 the coordinator's node pin sticks across two applies" \
  "$(is_clean "$out" "$rc" && [ "$(pin_of coord)" = 24.22.1 ]; echo $?)"
pin_fixture 24.22.0 24.22.0
out=$(pin_run --apply); rc=$?
check "2473 T3 a peer follows the node the coordinator ended on, in the same run" \
  "$(is_clean "$out" "$rc" && [ "$(pin_of worker)" = 24.22.1 ] && grep -q 'worker-a apply: node 24.22.1 installed' <<<"$out"; echo $?)"
pin_run --apply >/dev/null
check "2473 T3 the peer's pin sticks across a second apply" "$([ "$(pin_of worker)" = 24.22.1 ]; echo $?)"
pin_fixture 24.22.1 24.22.2
out=$(pin_run --apply); rc=$?
check "2473 a peer above the coordinator is never moved down and is left for the owner" \
  "$(left_has "$out" "$rc" 'worker-a node 24.22.2 above coord-a 24.22.1' && [ "$(pin_of worker)" = 24.22.2 ]; echo $?)"

pin_fixture 24.22.0 24.22.0
: > "$p2/coord/.tool-versions"; : > "$p2/coord/installed" # the coordinator has no node to read
out=$(pin_run --apply); rc=$?
check "2473 a coordinator with no node gets the latest one, and its peer follows" \
  "$(is_clean "$out" "$rc" && [ "$(pin_of coord)" = 24.22.1 ] && [ "$(pin_of worker)" = 24.22.1 ]; echo $?)"

not_set() { # <name> <marker file, or sed>
  pin_fixture 24.22.0 24.22.0
  cp "$tmp/bootstrap.log-only" "$fake_dotfiles/script/bootstrap-asdf-tools.sh" # leaves the pin, so only the node block can move it
  printf 'nodejs 24.21.0\n' > "$p2/coord/.tool-versions"; printf '  24.21.0\n' > "$p2/coord/installed"
  if [ "$2" = sed ]; then
    printf '#!/usr/bin/env bash\ncase "$*" in *.tool-versions) exit 1 ;; esac\nexec /usr/bin/sed "$@"\n' > "$p2/coord/bin/sed"; chmod +x "$p2/coord/bin/sed"
  else : > "$p2/coord/installed.$2"; fi
  out=$(pin_run --apply); rc=$?
  check "2473 $1: exits 1, names the node, keeps the old line, reports no install" \
    "$(left_has "$out" "$rc" 'coord-a apply: node 24.22.1 not set' && [ "$(pin_of coord)" = 24.21.0 ] && ! grep -q 'coord-a apply: node 24.22.1 installed' <<<"$out"; echo $?)"
}
not_set 'T4 row 10: an asdf install that adds nothing' noop
not_set 'T5 row 10: a failing pin write' sed
not_set 'T6 row 10: a failing asdf install' fail

pin_fixture 24.22.0 24.22.0
for h in coord worker; do # asdf is only a function, defined by a sourced asdf.sh
  mkdir -p "$p2/$h/.asdf"
  { echo 'asdf() {'; sed 1d "$p2/$h/bin/asdf" | sed 's/exit 1/return 1/; s/^exit 0$/return 0/'; echo '}'; } > "$p2/$h/.asdf/asdf.sh"
  /bin/rm "$p2/$h/bin/asdf"
done
out=$(pin_run --apply); rc=$?
check "2473 T7 asdf as a shell function still sets the node" \
  "$(is_clean "$out" "$rc" && [ "$(pin_of coord)" = 24.22.1 ] && [ "$(pin_of worker)" = 24.22.1 ]; echo $?)"
pin_fixture 24.22.0 24.22.0
/bin/rm "$p2/coord/bin/asdf" "$p2/worker/bin/asdf"
out=$(pin_run --apply); rc=$?
check "2473 T8 row 10: no asdf at all is named" "$(left_has "$out" "$rc" 'coord-a apply: node 24.22.1 not set: asdf not found'; echo $?)"
cp "$tmp/bootstrap.log-only" "$fake_dotfiles/script/bootstrap-asdf-tools.sh"

for k in orca_daemon_mismatch orca_stale_launchd orca_stale_daemon_file orca_unused_terminal_host; do
  check "K13 the lines include $k" "$(grep -q "^$k " <<<"$in_place"; echo $?)"
done
printf '%s\n' '{"hosts":["worker-a"],"repos":[]}' > "$tmp/fleet-hy-peer.json"
peer_report=$(hy_env FLEET_PULL_CONFIG="$tmp/fleet-hy-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/hy-ssh" FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools}}" \
  DOTFILES_DIR="$fake_dotfiles" "$fake_dotfiles/script/fleet-toolchain-check.sh" 2>&1)
check "K13 the check prints a peer's hygiene lines" "$(grep -q 'worker-a orca_stale_launchd com.stablyai.orca.terminal.abc.v73' <<<"$peer_report"; echo $?)"
linux_fixture
out=$(entry report Linux)
check "2430 Linux report names the unused release" "$(grep -q 'coord-a orca_unused_orcad orcad-0.0' <<<"$out"; echo $?)"

# The lib must also work under set -euo pipefail, and under zsh as a peer's login shell runs it
mac_fixture
want='orca_stale_launchd com.stablyai.orca.terminal.abc.v73
orca_stale_daemon_file daemon-v73.pid
orca_stale_daemon_file daemon-v73.sock
orca_unused_terminal_host terminal-host-old'
got=$(hy_env bash -euo pipefail -c '. "$1"; orca_report' _ "$here/lib/orca-daemon.sh")
check "2430 report under set -euo pipefail" "$([ "$got" = "$want" ]; echo $?)"
if command -v zsh >/dev/null 2>&1; then
  got=$(hy_env "$(command -v zsh)" -f -c 'emulate -L sh; . "$1"; orca_report; orca_busy_commands; orca_prune' _ "$here/lib/orca-daemon.sh")
  check "2430 report and prune under zsh" "$(grep -q 'orca_unused_terminal_host terminal-host-old' <<<"$got" && grep -q 'pruned folder terminal-host-old' <<<"$got" && [ -d "$D/terminal-host-live" ]; echo $?)"
fi

echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
