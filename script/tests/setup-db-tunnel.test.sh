#!/usr/bin/env bash
# Tests for setup-db-tunnel.sh (#3051). HOME is a temp folder and launchctl and uname are stubs, so no real agent is loaded.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
script="$here/../setup-db-tunnel.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" DB_TUNNEL_RETRY_SLEEP=0
export FLEET_PULL_CONFIG="$tmp/config.json"
mkdir -p "$HOME" "$tmp/bin"
pass=0 fail=0
check() { # <label> <command...>
  local label=$1; shift
  if "$@"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $label"; cat "$tmp/out"; fi
}

# launchctl stub: "loaded" is a file, and bootstrap fails while bootstrap-fails holds a number above 0.
cat >"$tmp/bin/launchctl" <<EOF
#!/bin/sh
echo "\$*" >>"$tmp/calls"
case "\$1" in
  print) [ -f "$tmp/loaded" ] ;;
  bootout) rm -f "$tmp/loaded" ;;
  bootstrap)
    n=\$(cat "$tmp/bootstrap-fails" 2>/dev/null || echo 0)
    if [ "\$n" -gt 0 ]; then echo \$((n - 1)) >"$tmp/bootstrap-fails"; exit 5; fi
    : >"$tmp/loaded" ;;
esac
EOF
printf '#!/bin/sh\necho Darwin\n' >"$tmp/bin/uname"
chmod +x "$tmp/bin/launchctl" "$tmp/bin/uname"
export PATH="$tmp/bin:$PATH"

run() { : >"$tmp/calls"; bash "$script" "$@" >"$tmp/out" 2>&1; ec=$?; }
has() { grep -Fq -- "$1" "$tmp/out"; }
tunnel=(--host example-db --local-port 15432 --remote-port 5432)
agents="$HOME/Library/LaunchAgents"
plist="$agents/local.db-tunnel.example-db.15432.plist"

plist_ok() { # <file>: the parsed plist runs exactly this ssh command and stays up
  python3 - "$1" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    d = plistlib.load(f)
assert d['ProgramArguments'] == [
    '/usr/bin/ssh', '-N', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30',
    '-o', 'ServerAliveCountMax=3', '-L', '127.0.0.1:15432:127.0.0.1:5432', 'example-db'], d
assert d['KeepAlive'] is True and d['RunAtLoad'] is True, d
assert d['Label'] == 'local.db-tunnel.example-db.15432', d
PY
}

# Dry run: a valid plist and the .env.local line, and nothing changed.
run --dry-run "${tunnel[@]}"
check "dry run exits 0" [ "$ec" = 0 ]
sed -n '/<?xml/,/<\/plist>/p' "$tmp/out" >"$tmp/dry.plist"
check "dry run prints a valid plist" plist_ok "$tmp/dry.plist"
check "dry run prints the loopback address for .env.local" has '@127.0.0.1:15432/<database>'
check "dry run writes nothing" [ ! -e "$HOME/Library" ]
check "dry run never calls launchctl" [ ! -s "$tmp/calls" ]

# Install, then re-run.
run "${tunnel[@]}"
check "install exits 0" [ "$ec" = 0 ]
check "install writes the plist" plist_ok "$plist"
check "install loads the agent" [ -f "$tmp/loaded" ]
check "install prints the loopback address" has '127.0.0.1:15432'
run "${tunnel[@]}"
check "second run exits 0" [ "$ec" = 0 ]
check "second run says it is installed" has 'already installed and loaded'
check "second run does not reload" [ "$(grep -c boot "$tmp/calls")" = 0 ]
rm -f "$tmp/loaded"
run "${tunnel[@]}"
check "an unloaded agent is loaded again" [ -f "$tmp/loaded" ]

# A changed port under the same label rewrites and reloads.
run --host example-db --local-port 15432 --remote-port 5433
check "a changed tunnel is rewritten" grep -Fq '127.0.0.1:15432:127.0.0.1:5433' "$plist"
check "a changed tunnel is reloaded" grep -q '^bootstrap ' "$tmp/calls"

# launchctl can refuse for a moment after bootout, or for good.
echo 2 >"$tmp/bootstrap-fails"
run "${tunnel[@]}"
check "a bootstrap that fails twice is retried" [ "$ec" = 0 ]
echo 99 >"$tmp/bootstrap-fails"; rm -f "$tmp/loaded"
run "${tunnel[@]}"
check "a bootstrap that never works exits 1" [ "$ec" = 1 ]
rm -f "$tmp/bootstrap-fails"

# Refusals. Each exits 2 and writes nothing.
refuse() { # <label> <args...>
  local label=$1 before; shift
  before=$(ls "$agents")
  run "$@"
  check "refuses $label" [ "$ec" = 2 ]
  check "refusing $label writes nothing" [ "$(ls "$agents")" = "$before" ]
}
for addr in 0.0.0.0 '*' 192.0.2.10 ::; do refuse "bind $addr" "${tunnel[@]}" --bind "$addr"; done
refuse "a bind address inside the port" --host example-db --local-port 0.0.0.0:15432 --remote-port 5432
refuse "port 0" --host example-db --local-port 0 --remote-port 5432
refuse "port 65536" --host example-db --local-port 65536 --remote-port 5432
refuse "an ssh option as host" --host -oProxyCommand=x --local-port 15432 --remote-port 5432
refuse "markup in the host" --host 'a</string>' --local-port 15432 --remote-port 5432
refuse "a path as label" "${tunnel[@]}" --label ../evil
refuse "no host" --local-port 15432 --remote-port 5432
echo '<plist><string>/bin/other</string></plist>' >"$agents/taken.plist"
refuse "a label another program uses" "${tunnel[@]}" --label taken
check "another program's plist is kept" grep -q /bin/other "$agents/taken.plist"

# Defaults from db_tunnel in the fleet pull config, and a flag that overrides one.
echo '{"db_tunnel": {"host": "cfg-db", "local_port": 16000, "remote_port": 5432}}' >"$tmp/config.json"
run --dry-run
check "config fills the ports" has '127.0.0.1:16000:127.0.0.1:5432'
check "config fills the host" has '<string>cfg-db</string>'
run --dry-run --local-port 16001
check "a flag overrides the config" has '127.0.0.1:16001:127.0.0.1:5432'
mkdir -p "$tmp/agent-state"
echo '{"hosts": [], "db_tunnel": {"host": "shared-db", "local_port": 16002, "remote_port": 5432}}' >"$tmp/agent-state/fleet-config.json"
export AGENT_STATE_DIR="$tmp/agent-state"
unset FLEET_PULL_CONFIG
run --dry-run
check "the shared fleet config is read when there is no fleet-pull.json" has '<string>shared-db</string>'
cp "$tmp/config.json" "$tmp/agent-state/fleet-pull.json"
run --dry-run
check "fleet-pull.json comes first" has '<string>cfg-db</string>'

echo "setup-db-tunnel: $pass passed, $fail failed"
[ "$fail" = 0 ]
