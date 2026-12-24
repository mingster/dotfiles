# Shared setup for fleet-toolchain-check.test.sh and its -probe, -orca-daemon and -verdict parts (#2900).
# Source it after setting here (the script dir). It sets tmp (removed on exit), a safe environment, check, pass and
# fail, and the fake_bin tools. The functions add the fixtures only some parts need. Call them in the order below:
# fleet_apply_host, fleet_peer_host, fleet_orca_stub_home, fleet_hygiene_tools.
# shellcheck shell=bash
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

fleet_apply_host() { # fake_dotfiles and fake_bin commands that log to apply_log, for --apply runs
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
}

fleet_peer_host() { # a second host behind peer-ssh; from here on claude fails on the coordinator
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
}

fleet_orca_stub_home() { # a HOME with a stale orca CLI, put first on PATH for the rest of the part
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
}

fleet_hygiene_tools() { # hy: every tool at its level version, for a fixture host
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
}
