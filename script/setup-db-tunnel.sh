#!/usr/bin/env bash
# Keep a database on another host reachable at 127.0.0.1 on this Mac, through a per user LaunchAgent that runs /usr/bin/ssh (#3051).
# Apps then connect to loopback only, so the macOS Local Network permission of the terminal app never applies to them.
# Usage: setup-db-tunnel.sh [--dry-run] [--host SSH_HOST] [--local-port P] [--remote-port P] [--label ID] [--bind 127.0.0.1]
# --host, --local-port and --remote-port default to db_tunnel in the fleet pull config ({"host", "local_port", "remote_port"}).
# --label defaults to local.db-tunnel.<host>.<local port>. --bind takes 127.0.0.1 and refuses everything else.
# --dry-run prints the plist and the commands and changes nothing. Safe to re-run: an installed, loaded, unchanged agent is left alone.
# ssh must reach the host with a key and no prompt. Remove: launchctl bootout gui/$(id -u)/<label>, then delete the plist.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
agent_state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}

die() { echo "setup-db-tunnel: $*" >&2; exit 2; }

from_config() { # <key>: db_tunnel.<key>, or nothing. The config file order is the one worker-startup.sh uses.
  local cfg=${FLEET_PULL_CONFIG:-} shared="$agent_state_dir/fleet-config.json"
  if [ -z "$cfg" ]; then
    cfg="$here/fleet-pull.config.json"
    if [ -f "$agent_state_dir/fleet-pull.json" ]; then
      cfg="$agent_state_dir/fleet-pull.json"
    elif [ -f "$shared" ] && jq -e 'has("repos") or has("hosts")' "$shared" >/dev/null 2>&1; then
      cfg=$shared
    fi
  fi
  [ -f "$cfg" ] || return 0
  jq -r --arg k "$1" '.db_tunnel[$k] // empty' "$cfg" || die "cannot read db_tunnel in $cfg"
}

need_port() { # <flag> <value>
  [[ "$2" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$2" -le 65535 ] || die "$1 needs a port from 1 to 65535, got '$2'"
}

dry_run='' host='' local_port='' remote_port='' label='' bind=127.0.0.1
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=1; shift; continue ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --host|--local-port|--remote-port|--label|--bind) [ -n "${2:-}" ] || die "$1 needs a value" ;;
    *) die "unknown argument $1" ;;
  esac
  case "$1" in
    --host) host=$2 ;;
    --local-port) local_port=$2 ;;
    --remote-port) remote_port=$2 ;;
    --label) label=$2 ;;
    --bind) bind=$2 ;;
  esac
  shift 2
done
[ -n "$host" ] || host=$(from_config host)
[ -n "$local_port" ] || local_port=$(from_config local_port)
[ -n "$remote_port" ] || remote_port=$(from_config remote_port)

[ "$bind" = 127.0.0.1 ] || die "refusing to bind $bind: the tunnel listens on 127.0.0.1 only"
# These values go into the plist and the ssh command line, so a leading dash (an ssh option) or a markup character is refused.
[[ "$host" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "--host needs an ssh host name, got '$host'"
need_port --local-port "$local_port"
need_port --remote-port "$remote_port"
label=${label:-local.db-tunnel.${host//@/-}.$local_port}
[[ "$label" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "--label takes letters, digits, dot, dash and underscore, got '$label'"

plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"

render() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/ssh</string>
    <string>-N</string>
    <string>-o</string>
    <string>ExitOnForwardFailure=yes</string>
    <string>-o</string>
    <string>ServerAliveInterval=30</string>
    <string>-o</string>
    <string>ServerAliveCountMax=3</string>
    <string>-L</string>
    <string>$bind:$local_port:127.0.0.1:$remote_port</string>
    <string>$host</string>
  </array>
  <key>KeepAlive</key>
  <true/>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
EOF
}

env_line() {
  echo "Then point the app at the tunnel. In its .env.local, set the database host and port to $bind:$local_port, for example:"
  echo "DATABASE_URL=<scheme>://<user>:<password>@$bind:$local_port/<database>"
}

if [ -n "$dry_run" ]; then
  render
  echo "Would write $plist"
  echo "Would run launchctl bootstrap $domain $plist"
  env_line
  exit 0
fi

[ "$(uname -s)" = Darwin ] || die "LaunchAgents need macOS (use --dry-run to see the plist)"
if [ -f "$plist" ] && ! grep -q '<string>/usr/bin/ssh</string>' "$plist"; then
  die "$plist exists and is not an ssh tunnel; pass another --label"
fi

loaded() { launchctl print "$domain/$label" >/dev/null 2>&1; }

if [ -f "$plist" ] && [ "$(cat "$plist")" = "$(render)" ]; then
  if loaded; then
    echo "$label is already installed and loaded"
    env_line
    exit 0
  fi
else
  mkdir -p "$(dirname "$plist")"
  render >"$plist.tmp"
  mv -f "$plist.tmp" "$plist"
fi
launchctl bootout "$domain/$label" 2>/dev/null || true
# bootout returns before the old agent is gone, and a bootstrap in that moment fails.
for try in 1 2 3 4 5; do
  if launchctl bootstrap "$domain" "$plist"; then
    echo "Installed and loaded $plist"
    env_line
    exit 0
  fi
  [ "$try" = 5 ] || sleep "${DB_TUNNEL_RETRY_SLEEP:-1}"
done
echo "setup-db-tunnel: wrote $plist but launchctl could not load it" >&2
exit 1
