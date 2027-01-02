#!/usr/bin/env bash
# fleet-health-check.sh against fake hosts. The fake ssh runs the real probe on this machine, with a home folder and
# stub commands per host, so nothing leaves the machine. Stubs print secret-looking text that must never come out.
# shellcheck disable=SC2016,SC2088 # the stubs and the script under test expand these themselves
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh disable=SC1091
. "$root/script/tests/lib/asdf-pin.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

unset FLEET_HEALTH_CONFIG FLEET_PULL_CONFIG FLEET_HEALTH_DB_PROBE FLEET_HEALTH_TIMEOUT FLEET_HEALTH_PATH AGENT_STATE_DIR
export FAKE_HOSTS="$tmp/hosts" FLEET_HEALTH_LOCAL_HOST=coord HOME="$tmp/home"
export FLEET_HEALTH_SSH="$tmp/ssh" FLEET_HEALTH_AGENTS_CMD="$tmp/agents"
export FLEET_HEALTH_USAGE_GATE="$tmp/usage-gate" FLEET_HEALTH_AGY_SIGNIN="$tmp/agy-signin"
mkdir -p "$FAKE_HOSTS" "$HOME" "$tmp/bin"
secret=PLANTEDSECRET1234567890
email=planted.email@example.test

cat > "$tmp/ssh" <<'EOF'
#!/usr/bin/env bash
# ssh <options> <host> <command>
remote=${*: -1}
set -- "${@:1:$#-1}"
export HOME="$FAKE_HOSTS/${*: -1}"
echo "debug: key ghp_PLANTEDSECRET1234567890" >&2
if [ -f "$HOME/unreachable" ]; then exit 255; fi
if [ -f "$HOME/hang" ]; then exec sleep 30; fi
FLEET_HEALTH_PATH="$HOME/bin:$FAKE_HOSTS/../bin:/usr/bin:/bin" bash -c "$remote"
EOF

cat > "$tmp/agents" <<'EOF'
#!/usr/bin/env bash
# check-fleet-agents.py --host <host> --json --state <dir>
[ "$1" = --host ] && [ "$3" = --json ] && [ -d "$5" ] || exit 2
cat "$FAKE_HOSTS/$2/agents.json"
EOF

cat > "$tmp/usage-gate" <<'EOF'
#!/usr/bin/env bash
# usage-gate.py show --host <host> --provider claude --json
if [ "${1:-}" = show ]; then
  host=""
  provider=""
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --host) host=$2; shift 2 ;;
      --provider) provider=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  [ "$provider" = claude ] || { echo "missing --provider claude" >&2; exit 2; }
  if [ -n "$host" ] && [ -f "$FAKE_HOSTS/$host/usage-gate.rc" ]; then
    exit "$(cat "$FAKE_HOSTS/$host/usage-gate.rc")"
  fi
  if [ -n "$host" ] && [ -f "$FAKE_HOSTS/$host/usage-gate.json" ]; then
    cat "$FAKE_HOSTS/$host/usage-gate.json"
  else
    printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"org_uuid":"org-test","source":"ssh:%s (token=%s)","carried":false}\n' "$host" "PLANTEDSECRET1234567890"
  fi
  exit 0
fi
exit 0
EOF

cat > "$tmp/agy-signin" <<'EOF'
#!/usr/bin/env bash
# agy-signin.py unavailable <host>
[ "${1:-}" = unavailable ] && [ -n "${2:-}" ] || exit 2
if [ -f "$FAKE_HOSTS/$2/agy.unavailable.rc" ]; then exit "$(cat "$FAKE_HOSTS/$2/agy.unavailable.rc")"; fi
[ -f "$FAKE_HOSTS/$2/agy.unavailable" ] && exit 0
exit 1
EOF

future_iso=$(python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)+d.timedelta(days=30)).strftime("%Y-%m-%dT%H:%M:%S.000Z"))')
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$tmp/bin/$1"; }
stub uname 'echo Darwin'
stub uptime 'echo "11:00  up 3 days, 2 users, load averages: $(cat "$HOME/load") 1.00 1.00"'
stub getconf 'echo 4'
stub vm_stat 'echo "Mach Virtual Memory Statistics: (page size of 16384 bytes)"; echo "Pages free: $(cat "$HOME/pages")."'
stub df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"; echo "/dev/x 1 1 $(cat "$HOME/disk_kb") 1% /"'
stub ps 'case "$*" in *pid=*) cat "$HOME/ps" ;; *) sed -E "s/^[0-9]+ [0-9]+ //" "$HOME/ps" ;; esac'
login='echo "Token: ghp_PLANTEDSECRET1234567890 sk-ant-PLANTEDSECRET1234567890"'
stub gh "$login"'; [ ! -f "$HOME/gh.out" ]'
stub claude 'rc=0; [ ! -f "$HOME/claude.rc" ] || rc=$(cat "$HOME/claude.rc")
if [ -f "$HOME/claude.out" ]; then cat "$HOME/claude.out"; fi
if [ -f "$HOME/claude.err" ]; then cat "$HOME/claude.err" >&2; fi
if [ ! -f "$HOME/claude.out" ] && [ ! -f "$HOME/claude.err" ] && [ "$rc" = 0 ]; then
  printf "{\"loggedIn\":true,\"authMethod\":\"claude.ai\",\"loginExpiresAt\":\"'"$future_iso"'\",\"email\":\"'"$email"'\",\"accessToken\":\"sk-ant-'"$secret"'\",\"cookie\":\"sid='"$secret"'\"}\n"
fi
exit "$rc"'
for tool in node bun git; do stub "$tool" "echo $tool v1.2.3"; done
stub orca 'case "${1:-} ${2:-}" in
  "environment list")
    rc=0; [ ! -f "$HOME/envs.rc" ] || rc=$(cat "$HOME/envs.rc")
    if [ -f "$HOME/envs.json" ]; then cat "$HOME/envs.json"; else echo "{\"ok\":true,\"result\":{\"environments\":[]}}"; fi
    exit "$rc" ;;
  "terminal list")
    env_sel=""
    shift 2
    while [ $# -gt 0 ]; do
      if [ "$1" = --environment ]; then env_sel=$2; shift 2; else shift; fi
    done
    if [ -n "$env_sel" ] && [ -f "$HOME/peer.$env_sel.sleep" ]; then sleep "$(cat "$HOME/peer.$env_sel.sleep")"; fi
    rc=0; [ -n "$env_sel" ] && [ -f "$HOME/peer.$env_sel.rc" ] && rc=$(cat "$HOME/peer.$env_sel.rc")
    if [ -n "$env_sel" ] && [ -f "$HOME/peer.$env_sel.json" ]; then
      cat "$HOME/peer.$env_sel.json"
    else
      echo "{\"ok\":true,\"result\":{\"terminals\":[],\"truncated\":false}}"
    fi
    exit "$rc" ;;
  *) echo "orca v1.2.3" ;;
esac'
stub agy 'case "${1:-} ${2:-}" in
  "login --status")
    rc=0; [ ! -f "$HOME/agy.login.rc" ] || rc=$(cat "$HOME/agy.login.rc")
    if [ -f "$HOME/agy.login.out" ]; then cat "$HOME/agy.login.out"; else echo "Signed in as '"$email"' (Google OAuth)."; fi
    [ ! -f "$HOME/agy.login.err" ] || cat "$HOME/agy.login.err" >&2
    exit "$rc" ;;
  "usage ")
    rc=0; [ ! -f "$HOME/agy.usage.rc" ] || rc=$(cat "$HOME/agy.usage.rc")
    if [ -f "$HOME/agy.usage.out" ]; then
      cat "$HOME/agy.usage.out"
    else
      printf "Gemini Models\tWeekly Limit Remaining\t98%%\t2027-01-03T02:53:50Z\n"
      printf "Gemini Models\tFive Hour Limit Remaining\t99%%\t2026-12-27T09:53:50Z\n"
      printf "Claude and GPT models\tWeekly Limit Remaining\t99%%\t2027-01-03T04:52:27Z\n"
    fi
    [ ! -f "$HOME/agy.usage.err" ] || cat "$HOME/agy.usage.err" >&2
    exit "$rc" ;;
  *) echo "agy v1.2.3" ;;
esac'
chmod +x "$tmp/ssh" "$tmp/agents" "$tmp/usage-gate" "$tmp/agy-signin" "$tmp"/bin/*

ago() { python3 -c 'import sys,datetime as d; print((d.datetime.now().astimezone()-d.timedelta(hours=float(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%S%z"))' "$1"; }
two_hours=$(ago 2)
seventeen_hours=$(ago 17)
wrap_end() { echo "$2 host=x automation=wrap-up-daily run=1 phase=end exit=$3 duration=9s summary=token=$secret" > "$FAKE_HOSTS/$1/.orca/logs/wrap-up-daily.log"; }
agents() { # <host> <verdict> <source> <account_mismatch> <agy usable> <alerts>
  printf '{"probed":[{"host":"%s","claude":{"verdict":"%s","source":"%s","account_mismatch":%s,"error":"Bearer %s"},"agy_usable":%s,"alerts":[%s]}]}\n' \
    "$1" "$2" "$3" "$4" "$secret" "$5" "$6" > "$FAKE_HOSTS/$1/agents.json"
}

healthy() { # <host>
  local home="$FAKE_HOSTS/$1"
  mkdir -p "$home/bin" "$home/.orca/logs" "$home/dotfiles/script" "$home/repo/.git" "$home/actions-runner-app"
  : > "$home/actions-runner-app/.runner"
  echo 1.50 > "$home/load"
  echo 500000 > "$home/pages"
  echo $((200 * 1048576)) > "$home/disk_kb"
  printf '%s\n' "1 0 /sbin/launchd" "50 1 $home/actions-runner-app/bin.2.3/Runner.Listener run" \
    "60 1 /Applications/Chrome --type=renderer --headless" "61 50 /Applications/Chrome --headless" \
    "75 1 /Applications/Orca.app/Contents/MacOS/Orca" > "$home/ps"
  wrap_end "$1" "$two_hours" 0
  agents "$1" allowed "ssh:$1 (keychain)" false true ""
  : > "$home/stale"
  cp -R "$root/script/lib" "$home/dotfiles/script/"
  echo 'cat "$HOME/stale"' > "$home/dotfiles/script/check-stale-worktrees.sh"
  echo 'fleet-host-check: 9 passed, 0 failed' > "$home/hostcheck"
  printf '%s\n' 'cat "$HOME/hostcheck"' 'while [ $# -gt 0 ]; do' \
    'if [ -f "$HOME/db.down" ]; then echo "FAIL tcp $2: unreachable"; else echo "PASS tcp $2: reachable"; fi; shift 2; done' \
    > "$home/dotfiles/script/check-fleet-host.sh"
}

run() { # <arg>...: sets rc; output in $tmp/stdout and $tmp/stderr
  rc=0
  bash "$root/script/fleet-health-check.sh" --out-dir "$tmp/out" "$@" > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
}
no_leak() {
  if grep -rqE "PLANTEDSECRET|planted\.email@example\.test" "$tmp/stdout" "$tmp/stderr" "$tmp/out"; then fail "$1: a secret or email came out"; fi
}
alerts() { # prints "level host check" per alert, sorted
  python3 -c 'import json,sys
for a in sorted((a["level"], a["host"], a["check"]) for a in json.load(open(sys.argv[1]))["alerts"]): print(*a)' "$tmp/out/fleet-health-daily.json"
}
said() { grep -Fq -- "$1" "$tmp/out/fleet-health-daily.md" || { cat "$tmp/out/fleet-health-daily.md" >&2; fail "report does not say: $1"; }; }

# --- All healthy: exit 0, both reports, nothing to say with --check.
healthy hosta
healthy hostb
# hostc is such a Mac too, and its usage reading comes from the cache of an earlier run.
healthy hostc
printf '{"loggedIn":false,"authMethod":"claude.ai"}\n' > "$FAKE_HOSTS/hostc/claude.out"
echo 1 > "$FAKE_HOSTS/hostc/claude.rc"
printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"source":"/state/usage-gate/hosts/hostc/claude-rate-limits.json","carried":false}\n' > "$FAKE_HOSTS/hostc/usage-gate.json"
agents hostc allowed "/state/usage-gate/hosts/hostc/claude-rate-limits.json" false true ""
# hostb is a Mac whose keychain ssh cannot read (no keychain text on stderr), and a Linux timer host that logs no phase=end line.
printf '{"loggedIn":false,"authMethod":"claude.ai"}\n' > "$FAKE_HOSTS/hostb/claude.out"
echo 1 > "$FAKE_HOSTS/hostb/claude.rc"
echo "$two_hours wrap-up-daily [7] round ok: repos=1 seconds=9" > "$FAKE_HOSTS/hostb/.orca/logs/wrap-up-daily.log"
echo '{"hosts":["hosta","hostb"],"repos":["~/repo"]}' > "$tmp/config.json"
export FLEET_HEALTH_CONFIG="$tmp/config.json"
FLEET_HEALTH_HOSTS="hosta hostb hostc" FLEET_HEALTH_DB_PROBE="db.test:5432" run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "healthy fleet exits $rc"; }
[ ! -s "$tmp/stdout" ] || fail "--check prints on a healthy fleet"
[ -z "$(alerts)" ] || fail "healthy fleet has alerts: $(alerts)"
said "| db | ok | reachable: db.test:5432 |"
said "| browsers | ok | 0 orphan headless browsers |"
said "| codex | skip | codex is not installed |"
said "ssh cannot read the Mac keychain"
no_leak healthy
if grep -Eq ' --? |–|—' "$tmp/out/fleet-health-daily.md"; then fail "dash used as punctuation in the report"; fi
[ "$(find "$tmp/out" -type f | wc -l | tr -d ' ')" = 2 ] || fail "leftover files in the report folder"

# --- Every failure at once: each host and check is named, and only those.
for host in down lowdisk fulldisk wrapfail wrapold wrapnone claudeacct claudeout claudeexp claudehang ghout agyout codexout daemon power runner db busy; do healthy "$host"; done
f=$FAKE_HOSTS
: > "$f/down/unreachable"
echo 104857599 > "$f/lowdisk/disk_kb" # 1 KB under 100 GB
echo 52428799 > "$f/fulldisk/disk_kb" # 1 KB under 50 GB
wrap_end wrapfail "$two_hours" 1
wrap_end wrapold "$seventeen_hours" 0
rm "$f/wrapnone/.orca/logs/wrap-up-daily.log"
agents claudeacct allowed "ssh:claudeacct" true true '"account_mismatch"'
echo 1 > "$f/claudeout/claude.rc" # signed out, and the usage reading came from another host
printf '{"loggedIn":false,"authMethod":"claude.ai","email":"%s"}\n' "$email" > "$f/claudeout/claude.out"
printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"source":"same-org-peer:hosta","carried":false}\n' > "$f/claudeout/usage-gate.json"
agents claudeout allowed "same-org-peer:hosta" false true ""
echo 142 > "$f/claudehang/claude.rc" # hit the time limit: a fresh usage reading must not hide it
agents claudeexp unknown "ssh:claudeexp" false true '"claude_unknown"'
printf '[{"provider":"claude","verdict":"unknown","reason":"no reading"}]\n' > "$f/claudeexp/usage-gate.json"
: > "$f/ghout/gh.out"
agents agyout allowed "ssh:agyout" false false '"agy_unavailable"'
: > "$f/agyout/agy.unavailable"
printf '#!/usr/bin/env bash\necho sk-%s\nexit 1\n' "$secret" > "$f/codexout/bin/codex"
chmod +x "$f/codexout/bin/codex"
printf '%s\n' "FAIL orca-daemon: orca_daemon_mismatch app-old app-new 42. Reopen Orca" "fleet-host-check: 8 passed, 1 failed" > "$f/daemon/hostcheck"
printf '%s\n' "FAIL pmset sleep: expected 0, got 5 password=$secret https://u:$secret@x.test" "fleet-host-check: 8 passed, 1 failed" > "$f/power/hostcheck"
printf '%s\n' "1 0 /sbin/launchd" "75 1 /Applications/Orca.app/Contents/MacOS/Orca" > "$f/runner/ps"
: > "$f/db/db.down"
echo 8.00 > "$f/busy/load"
echo 1000 > "$f/busy/pages"
echo "stale tree" > "$f/busy/stale"
echo "70 1 /Applications/Chrome --headless=new" >> "$f/busy/ps"
hosts=$(cd "$f" && echo *)
FLEET_HEALTH_HOSTS=$hosts FLEET_HEALTH_DB_PROBE="db.test:5432" run
[ "$rc" = 1 ] || { cat "$tmp/stderr" >&2; fail "degraded fleet exits $rc"; }
cat > "$tmp/want" <<'EOF'
P0 down ssh
P0 fulldisk disk
P1 agyout agy
P1 agyout agy_auth
P1 claudeacct claude
P1 claudeexp claude
P1 claudehang claude
P1 claudehang claude_auth
P1 claudeout claude
P1 claudeout claude_auth
P1 codexout codex
P1 daemon orca_daemon
P1 db db
P1 ghout gh
P1 lowdisk disk
P1 power host_readiness
P1 runner runners
P1 wrapfail wrap_up
P1 wrapnone wrap_up
P1 wrapold wrap_up
P2 busy browsers
P2 busy load
P2 busy ram
P2 busy worktrees
P2 claudeexp claude_auth
EOF
alerts > "$tmp/got"
diff "$tmp/want" "$tmp/got" >&2 || fail "alerts differ from the expected list"
for text in "LOW_DISK under 100 GB" "LOW_DISK under 50 GB" "last wrap-up-daily exit=1" "stale over 16 hours" \
  "account_mismatch" "agy unusable" "orca_daemon_mismatch" "GitHub runner not running: actions-runner-app" "unreachable: db.test:5432"; do
  said "$text"
done
grep -Fq "P1 ghout gh: logged out" "$tmp/stdout" || fail "summary does not name the gh alert"
no_leak degraded

# --- A host that connects and then hangs is cut off at the time limit.
healthy slow
: > "$f/slow/hang"
FLEET_HEALTH_TIMEOUT=2 FLEET_HEALTH_HOSTS=slow run --check
[ "$rc" = 1 ] || fail "hanging host exits $rc"
grep -Fxq "P0 slow ssh: unreachable: no answer over ssh within 2 seconds" "$tmp/stdout" || fail "hanging host is not named"

# --- P2 alone is a note, not a failure. Then the views, which exit the same way.
FLEET_HEALTH_HOSTS=busy run
[ "$rc" = 0 ] || fail "P2 alone exits $rc"
grep -Fq "P2 busy load" "$tmp/stdout" || fail "summary leaves out the P2 note"
FLEET_HEALTH_HOSTS=ghout run --json
[ "$rc" = 1 ] || fail "--json exits $rc"
cmp -s "$tmp/stdout" "$tmp/out/fleet-health-daily.json" || fail "--json differs from the file"
FLEET_HEALTH_HOSTS=ghout run --md
cmp -s "$tmp/stdout" "$tmp/out/fleet-health-daily.md" || fail "--md differs from the file"

# --- Hosts from the config, plus this host, which runs the probe without ssh.
mkdir -p "$tmp/copy/script"
cp "$root/script/fleet-health-check.sh" "$tmp/copy/script/"
cp -R "$root/script/lib" "$tmp/copy/script/"
healthy coord
cp "$f/coord/dotfiles/script/"*.sh "$tmp/copy/script/"
cp "$tmp/config.json" "$f/coord/config.json"
HOME="$f/coord" FLEET_HEALTH_CONFIG='~/config.json' FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" bash "$tmp/copy/script/fleet-health-check.sh" --out-dir "$tmp/out" > "$tmp/stdout" 2>&1 ||
  { cat "$tmp/stdout" >&2; fail "config hosts plus this host should be healthy"; }
grep -Fq "fleet health: healthy, 3 hosts" "$tmp/stdout" || fail "this host was not added to the config hosts"

# --- The probe's own PATH: a bare one still finds node in the asdf shims, and Orca.app wins over an old copy.
bare="$tmp/bare"
mkdir -p "$bare/.asdf/shims" "$bare/.local/bin" "$bare/app" "$bare/dotfiles/script"
cp -R "$root/script/lib" "$bare/dotfiles/script/"
printf '#!/bin/sh\necho v77.1.2\n' > "$bare/.asdf/shims/node"
printf '#!/bin/sh\necho 77.3.4\n' > "$bare/app/orca"
printf '#!/bin/sh\necho 0.0.1\n' > "$bare/.local/bin/orca"
chmod +x "$bare/.asdf/shims/node" "$bare/app/orca" "$bare/.local/bin/orca"
env -i HOME="$bare" PATH=/usr/bin:/bin FLEET_ORCA_APP_BIN="$bare/app" bash "$root/script/fleet-health-check.sh" --probe "" > "$tmp/probe"
grep -Fxq "version node 77.1.2" "$tmp/probe" || fail "node in the asdf shims is not found: $(grep 'version node' "$tmp/probe")"
grep -Fxq "version orca 77.3.4" "$tmp/probe" || fail "an old orca copy wins: $(grep 'version orca' "$tmp/probe")"

# --- --auto-heal (#2991): one pass per host with a recoverable finding, a new check, and only solved alerts go away.
export FLEET_ORCA_APP_BIN="$tmp/app" APP_PATH_DIRS="$tmp/apps" FLEET_PROBE_OS=Darwin FLEET_PROBE_KILL_CMD="$tmp/bin/fakekill"
export FLEET_HEALTH_USAGE_GATE="$tmp/bin/usage-gate" HEAL_LOG="$tmp/heal.log"
unset USAGE_GATE_STATE FLEET_ORCA_SUPPORT_DIR FLEET_ORCA_WAIT_SECS FLEET_PROBE_PS_CMD FLEET_PROBE_LAUNCHCTL_CMD NODE_MODULES_STORE_ROOT
log='echo "$(basename "$HOME") $(basename "$0") $*" >> "$HEAL_LOG"; '
stub orca 'case "$1 $2" in
  "account list") cat "$HOME/accounts" ;;
  "account select") '"$log"'cp "$HOME/agents.healed" "$HOME/agents.json"; [ ! -f "$HOME/leaves" ] || : > "$HOME/unreachable" ;;
  "orchestration worker-list") cat "$HOME/workers" ;;
  "terminal list")
    env_sel=""
    shift 2
    while [ $# -gt 0 ]; do
      if [ "$1" = --environment ]; then env_sel=$2; shift 2; else shift; fi
    done
    if [ -n "$env_sel" ] && [ -f "$HOME/peer.$env_sel.sleep" ]; then sleep "$(cat "$HOME/peer.$env_sel.sleep")"; fi
    rc=0; [ -n "$env_sel" ] && [ -f "$HOME/peer.$env_sel.rc" ] && rc=$(cat "$HOME/peer.$env_sel.rc")
    if [ -n "$env_sel" ] && [ -f "$HOME/peer.$env_sel.json" ]; then
      cat "$HOME/peer.$env_sel.json"
    else
      echo "{\"ok\":true,\"result\":{\"terminals\":[],\"truncated\":false}}"
    fi
    exit "$rc" ;;
  "environment list")
    rc=0; [ ! -f "$HOME/envs.rc" ] || rc=$(cat "$HOME/envs.rc")
    if [ -f "$HOME/envs.json" ]; then cat "$HOME/envs.json"; else echo "{\"ok\":true,\"result\":{\"environments\":[]}}"; fi
    exit "$rc" ;;
  *) echo orca v1.2.3 ;;
esac'
stub asdf "$log"'printf "#!/bin/sh\necho v77.1.2\n" > "$HOME/bin/node"'
stub launchctl '[ "$1" != list ] || { echo "PID Status Label"; exit; }; '"$log"'cp "$HOME/ps.healed" "$HOME/ps"'
stub osascript "$log"
stub fakekill "$log"'grep -v "^$1 " "$HOME/ps" > "$HOME/ps.new"; mv "$HOME/ps.new" "$HOME/ps"'
stub open "$log"'echo "fleet-host-check: 9 passed, 0 failed" > "$HOME/hostcheck"'
stub usage-gate 'if [ "${1:-}" = show ]; then
  printf "[{\"provider\":\"claude\",\"verdict\":\"allowed\",\"weekly_used\":40.0,\"ceiling\":99.0,\"headroom\":59.0}]\n"
  exit 0
fi
'"$log"
stub ps 'case "$*" in
  "-ww -o args= -p "*) awk -v p="${*: -1}" "\$1 == p { \$1 = \$2 = \"\"; sub(/^ +/, \"\"); print; f = 1 } END { exit !f }" "$HOME/ps" ;;
  *pid=*) cat "$HOME/ps" ;;
  *) sed -E "s/^[0-9]+ [0-9]+ //" "$HOME/ps" ;;
esac'
chmod +x "$tmp"/bin/*
mkdir -p "$tmp/app"; cp "$tmp/bin/orca" "$tmp/app/orca"
accounts() { # <file> <own org>
  printf '{"ok":true,"result":{"claude":{"accounts":[],"activeAccountId":null,"systemDefaultOrganizationUuid":"%s"},"rateLimits":{"claude":{"weekly":{"usedPercent":5}}},"note":"%s"}}\n' "$2" "$secret" > "$1"
}
accounts "$HOME/accounts" ORG
sick() { # every host broken in the way its name says
  : > "$HEAL_LOG"
  rm -f "$tmp/out/fleet-health-state.json"
  local host daemon
  for host in hacct hout hnode hrunner hdaemon hbusy hdisk hwell; do
    rm -rf "${f:?}/$host"; healthy "$host"
    cp -R "$root/script/lib" "$f/$host/dotfiles/script/"
    echo '{"ok":true,"result":{"workers":[],"scope":{"source":"all"}}}' > "$f/$host/workers"
    accounts "$f/$host/accounts" ORG
  done
  cp "$f/hacct/agents.json" "$f/hacct/agents.healed"
  agents hacct allowed "ssh:hacct" true true '"account_mismatch"'
  echo 1 > "$f/hout/claude.rc" # signed out: no account of the organization, a person must sign in
  agents hout unknown "ssh:hout" false true '"claude_unknown"'
  accounts "$f/hout/accounts" other
  echo 'nodejs 77.1.2' > "$f/hnode/.tool-versions"
  printf '#!/bin/sh\nexit 126\n' > "$f/hnode/bin/node"; chmod +x "$f/hnode/bin/node"
  cp "$f/hrunner/ps" "$f/hrunner/ps.healed"
  printf '%s\n' "1 0 /sbin/launchd" "75 1 /Applications/Orca.app/Contents/MacOS/Orca" > "$f/hrunner/ps"
  echo "gui/actions.runner.x.plist" > "$f/hrunner/actions-runner-app/.service"
  for host in hdaemon hbusy; do
    daemon="$f/$host/Library/Application Support/orca/daemon-host/macos/terminal-host-old/bin/orca-terminal-host"
    echo "42 1 $daemon --listen x" >> "$f/$host/ps"
    printf '%s\n' "FAIL orca-daemon: orca_daemon_mismatch app-old app-new 42. Reopen Orca" "fleet-host-check: 8 passed, 1 failed" > "$f/$host/hostcheck"
  done
  echo '{"ok":true,"result":{"workers":[{}],"scope":{"source":"all"}}}' > "$f/hbusy/workers"
  echo 52428799 > "$f/hdisk/disk_kb"
  echo "stale tree" > "$f/hdisk/stale"
  wrap_end hdisk "$two_hours" 1
  printf '%s\n' 'echo "$(basename "$HOME") wrap-up $*" >> "$HEAL_LOG"; : > "$HOME/stale"; echo 209715200 > "$HOME/disk_kb"' \
    '[ "$1" != --daily ] || echo "$(date +%Y-%m-%dT%H:%M:%S%z) wrap-up-daily [7] round ok: repos=1" >> "$WRAP_UP_DAILY_LOG"' > "$f/hdisk/dotfiles/script/wrap-up.sh"
}
heal_run() { FLEET_HEALTH_HOSTS="hacct hout hnode hrunner hdaemon hbusy hdisk hwell" FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run "$@"; }

sick
heal_run
[ "$rc" = 1 ] || { cat "$tmp/stderr" >&2; fail "broken fleet exits $rc"; }
[ ! -s "$HEAL_LOG" ] || { cat "$HEAL_LOG" >&2; fail "the check changed a host without --auto-heal"; }
if grep -Eq '"heals"|Auto-recovery|node_pin' "$tmp/out/"*; then fail "the default report mentions recovery"; fi
for want in "P0 hdisk disk" "P1 hacct claude" "P1 hbusy orca_daemon" "P1 hdaemon orca_daemon" "P1 hdisk wrap_up" "P1 hout claude" "P1 hrunner runners"; do
  alerts | grep -Fx "$want" >/dev/null || fail "not broken as planned: $want"
done

heal_run --auto-heal
[ "$rc" = 1 ] || { cat "$tmp/stderr" >&2; fail "--auto-heal exits $rc with three alerts left"; }
[ "$(alerts)" = "$(printf '%s\n' "P1 hbusy orca_daemon" "P1 hout claude" "P1 hout claude_auth")" ] || { cat "$tmp/out/fleet-health-daily.md" >&2; fail "wrong alerts after --auto-heal"; }
python3 -c 'import json,sys
report = json.load(open(sys.argv[1]))
for h in report["heals"]:
    assert sorted(h) == ["action", "check", "detail", "host", "status"], h
    print(h["host"], h["check"], h["status"])' "$tmp/out/fleet-health-daily.json" | sort -u > "$tmp/got"
cat > "$tmp/want" <<'WANT'
hacct claude healed
hbusy orca_daemon deferred
hdaemon orca_daemon healed
hdisk disk healed
hdisk worktrees healed
hdisk wrap_up healed
hnode toolchain healed
hout claude failed
hrunner runners healed
WANT
diff "$tmp/want" "$tmp/got" >&2 || { cat "$tmp/out/fleet-health-daily.md" >&2; fail "heals differ from the expected list"; }
for want in "hacct orca account select --agent claude --account system" "hnode asdf install nodejs 77.1.2" "hdaemon fakekill 42" "hdisk wrap-up --daily"; do
  [ "$(grep -Fxc "$want" "$HEAL_LOG")" = 1 ] || { cat "$HEAL_LOG" >&2; fail "not run exactly once: $want"; }
done
[ "$(grep -c 'usage-gate publish' "$HEAL_LOG")" = 1 ] && grep -F "usage-gate publish --host hacct" "$HEAL_LOG" >/dev/null || fail "the shared reading must go to hacct only"
if grep -Eq '^(hwell|hbusy) ' "$HEAL_LOG"; then fail "a healthy or a busy host was changed"; fi
said "## Auto-recovery"
said "* healed: hdaemon orca_daemon, restart Orca and end the old terminal daemon. Result:"
said "active workers: 1"
if grep -Eq ' --? |–|—|^- ' "$tmp/out/fleet-health-daily.md"; then fail "dash used as punctuation in the recovery report"; fi
no_leak auto-heal

# A heal that ran but changed nothing is a failure, and it is tried once only.
sick
cp "$f/hacct/agents.json" "$f/hacct/agents.healed"
FLEET_HEALTH_HOSTS=hacct FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
[ "$(alerts)" = "P1 hacct claude" ] || fail "an alert that is still true was cleared"
said "but the check still fails"
[ "$(grep -c 'account select' "$HEAL_LOG")" = 1 ] || fail "a failed heal was tried again"
# Second run on the already-attempted fingerprint performs 0 heals and downgrades to escalate.
FLEET_HEALTH_HOSTS=hacct FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
[ "$(grep -c 'account select' "$HEAL_LOG")" = 1 ] || fail "second run retried an already-attempted fingerprint"
said "* escalate: hacct claude"

# Two dead runners, one comes back: only the other one counts as failed.
sick
mkdir -p "$f/hrunner/actions-runner-two"; : > "$f/hrunner/actions-runner-two/.runner"
FLEET_HEALTH_HOSTS=hrunner FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
[ "$(alerts)" = "P1 hrunner runners" ] || fail "the second dead runner lost its alert"
said "* healed: hrunner runners, restart GitHub runner actions-runner-app."
said "* failed: hrunner runners, restart GitHub runner actions-runner-two."

# A host that is gone after the pass was never confirmed, so nothing on it counts as healed.
sick
: > "$f/hacct/leaves"
FLEET_HEALTH_HOSTS=hacct FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
[ "$(alerts)" = "P0 hacct ssh" ] || fail "the host that left has the wrong alerts"
said "* failed: hacct claude"
said "but the host could not be checked again"

# A host with no reading at all gets no shared one: it would look like the host's own and hide a real sign out.
sick
cp "$f/hout/agents.json" "$f/hacct/agents.json"; cp "$f/hout/agents.json" "$f/hacct/agents.healed"
FLEET_HEALTH_HOSTS=hacct FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
[ "$(alerts)" = "P1 hacct claude" ] || fail "a host with no usage reading lost its alert"
grep -F "account select" "$HEAL_LOG" >/dev/null || fail "the matching account was not selected"
if grep -F publish "$HEAL_LOG" >/dev/null; then fail "a shared reading was sent to a host with no reading"; fi

# Nothing to do: the section says so, and an unreachable host is left alone.
FLEET_HEALTH_HOSTS="hwell down" FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
said "Nothing to recover."
[ "$(alerts)" = "P0 down ssh" ] || fail "the unreachable host lost its alert"

# This host is the coordinator: a stale daemon here is never restarted.
sick
cp "$f/hdaemon/"{ps,hostcheck,workers} "$f/coord/"
cp -R "$root/script/lib" "$root/script/fleet-health-heal.sh" "$tmp/copy/script/"
rc=0
HOME="$f/coord" FLEET_HEALTH_HOSTS=coord FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" bash "$tmp/copy/script/fleet-health-check.sh" --auto-heal --out-dir "$tmp/out" > "$tmp/stdout" 2>&1 || rc=$?
said "* deferred: coord orca_daemon"
said "this host is the coordinator"
[ ! -s "$HEAL_LOG" ] || fail "Orca was touched on the coordinator"

# --- LaunchAgents (#3006): read only. Healthy is OK. A crash loop is P1. A failed job, a missing program, or a leftover is P2.
agent_home() { # <host>
  healthy "$1"
  mkdir -p "$FAKE_HOSTS/$1/bin" "$FAKE_HOSTS/$1/Library/LaunchAgents"
  cat > "$FAKE_HOSTS/$1/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/launchctl.log"
case "$1" in
  list) cat "$HOME/launchctl.list" ;;
  print) cat "$HOME/launchctl.print.${2##*/}" 2>/dev/null || true ;;
  *) printf '%s\n' "forbidden $*" >> "$HOME/launchctl.log"; exit 9 ;;
esac
EOF
  printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$*" >> "$HOME/forbidden.log"; exit 9' > "$FAKE_HOSTS/$1/bin/osascript"
  cp "$FAKE_HOSTS/$1/bin/osascript" "$FAKE_HOSTS/$1/bin/sfltool"
  # Linux has no plutil, so a Mac run must not lean on it either.
  printf '%s\n' '#!/usr/bin/env bash' 'exit 127' > "$FAKE_HOSTS/$1/bin/plutil"
  chmod +x "$FAKE_HOSTS/$1/bin/"{launchctl,osascript,sfltool,plutil}
  printf '%s\n' "PID Status Label" > "$FAKE_HOSTS/$1/launchctl.list"
}
agent_job() { # <host> <pid> <status> <label> <print body>
  printf '%s %s %s\n' "$2" "$3" "$4" >> "$FAKE_HOSTS/$1/launchctl.list"
  printf '%s\n' "$5" > "$FAKE_HOSTS/$1/launchctl.print.$4"
}
agent_plist() { # <host> <filename> <label or -> <program or ->
  local program="" label=""
  [ "$3" = - ] || label="  <key>Label</key><string>$3</string>"
  [ "$4" = - ] || program="  <key>ProgramArguments</key><array><string>$4</string></array>"
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
    "$label" "$program" '</dict></plist>' > "$FAKE_HOSTS/$1/Library/LaunchAgents/$2"
}
no_agent_mutate() { # <host>
  if [ -s "$FAKE_HOSTS/$1/forbidden.log" ]; then fail "$1 called osascript or sfltool"; fi
  if grep -Eq 'bootout|bootstrap|kickstart|enable|disable|remove' "$FAKE_HOSTS/$1/launchctl.log" 2>/dev/null; then
    fail "$1 changed a LaunchAgent"
  fi
}

agent_home laok
agent_job laok - 0 com.example.healthy $'state = running\nruns = 2\nlast exit code = 1\nproperties = runatload'
agent_job laok - 9 com.apple.fixture $'state = spawn scheduled\nruns = 40\nlast exit code = 9'
printf '%s\n' '#!/usr/bin/env bash' > "$tmp/agent-program"
chmod +x "$tmp/agent-program"
agent_plist laok com.example.healthy.plist com.example.healthy "$tmp/agent-program"
# launchd accepts a comment with two dashes, which strict XML does not.
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict><!-- runs with --quiet -->' \
  '<key>Label</key><string>com.example.comment</string>' \
  "<key>Program</key><string>$tmp/agent-program</string>" '</dict></plist>' > "$FAKE_HOSTS/laok/Library/LaunchAgents/com.example.comment.plist"
python3 -c 'import plistlib, sys; plistlib.dump({"Label": "com.example.binary", "Program": sys.argv[1]}, open(sys.argv[2], "wb"), fmt=plistlib.FMT_BINARY)' \
  "$tmp/agent-program" "$FAKE_HOSTS/laok/Library/LaunchAgents/com.example.binary.plist"
agent_plist laok com.apple.fixture.plist com.apple.fixture /no/such/apple-program
FLEET_HEALTH_HOSTS=laok run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "healthy LaunchAgents exit $rc"; }
[ -z "$(alerts)" ] || fail "healthy LaunchAgents have alerts: $(alerts)"
said "| launchagents | ok | OK |"
said "| support_bots | skip | no support-bot-health config on host |"
if grep -q 'com.apple.fixture' "$FAKE_HOSTS/laok/launchctl.log"; then fail "an Apple label was inspected"; fi
no_agent_mutate laok
if grep -Eq ' --? |–|—' "$tmp/out/fleet-health-daily.md"; then fail "dash used as punctuation in the LaunchAgents report"; fi

agent_home lacrash
agent_job lacrash - 1 com.example.crash $'state = spawn scheduled\nruns = 4\nlast exit code = 1'
agent_job lacrash 8 7 com.example.loop $'state = running\nruns = 20\nlast exit code = 7\nproperties = runatload'
agent_job lacrash - 78 com.example.named $'state = not running\nruns = 500\nlast exit code = 78: EX_CONFIG'
agent_job lacrash - 1 com.example.alive $'state = not running\nruns = 3\nlast exit code = 1\nproperties = keepalive | runatload'
FLEET_HEALTH_HOSTS=lacrash run --check
[ "$rc" = 1 ] || fail "crash looping LaunchAgents exit $rc"
alerts | grep -Fxq "P1 lacrash launchagents" || { alerts >&2; fail "crash loop is not P1"; }
for text in "com.example.crash: crash loop, state spawn scheduled" \
  "com.example.loop: crash loop, exit 7 after 20 runs" \
  "com.example.named: crash loop, exit 78 after 500 runs" \
  "com.example.alive: crash loop, KeepAlive exited after 3 runs"; do
  said "$text"
done
no_agent_mutate lacrash

agent_home lafail
agent_job lafail - 78 com.example.named $'state = not running\nruns = 1\nlast exit code = 78: EX_CONFIG\nproperties = runatload'
agent_job lafail - 23 com.example.failed $'state = not running\nruns = 1\nlast exit code = 23\nproperties = runatload'
agent_job lafail - 5 com.example.once $'state = not running\nruns = 1\nlast exit code = 5\nproperties = keepalive | runatload'
agent_plist lafail com.example.missing.plist com.example.missing /no/such/program
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
  '  <key>Label</key><string>com.example.other</string>' \
  '  <key>Program</key><string>/no/such/other</string>' \
  '</dict></plist>' > "$FAKE_HOSTS/lafail/Library/LaunchAgents/com.example.other.plist"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
  '  <key>Label</key><string>com.example.both</string>' '  <key>Program</key><string>/no/such/both</string>' \
  '  <key>ProgramArguments</key><array><string>/bin/sh</string></array>' \
  '</dict></plist>' > "$FAKE_HOSTS/lafail/Library/LaunchAgents/com.example.both.plist"
agent_plist lafail empty.plist - -
: > "$FAKE_HOSTS/lafail/Library/LaunchAgents/blank.plist"
: > "$FAKE_HOSTS/lafail/Library/LaunchAgents/old.disabled"
: > "$FAKE_HOSTS/lafail/Library/LaunchAgents/old.bak"
: > "$FAKE_HOSTS/lafail/Library/LaunchAgents/old.bak1"
FLEET_HEALTH_HOSTS=lafail run
[ "$rc" = 0 ] || fail "LaunchAgent notes alone exit $rc"
alerts | grep -Fxq "P2 lafail launchagents" || { alerts >&2; fail "failed LaunchAgent is not P2"; }
for text in "com.example.failed: exit 23" "com.example.named: exit 78" "com.example.both: program missing /no/such/both" "com.example.once: exit 5" \
  "com.example.missing: program missing /no/such/program" \
  "com.example.other: program missing /no/such/other" "empty.plist: no Label" "blank.plist: no Label" \
  "old.disabled: leftover file" "old.bak: leftover file" "old.bak1: leftover file"; do
  said "$text"
done
if grep -Fq "com.example.once: crash loop" "$tmp/out/fleet-health-daily.md"; then fail "one KeepAlive exit is a crash loop"; fi
FLEET_HEALTH_HOSTS=lafail run --check
[ "$rc" = 0 ] || fail "P2 LaunchAgents fail --check"
[ ! -s "$tmp/stdout" ] || fail "--check prints a LaunchAgent note"
no_agent_mutate lafail
if grep -Eq ' --? |–|—' "$tmp/out/fleet-health-daily.md"; then fail "dash used as punctuation in the LaunchAgent notes"; fi

agent_home lalinux
printf '%s\n' '#!/usr/bin/env bash' 'echo Linux' > "$FAKE_HOSTS/lalinux/bin/uname"
chmod +x "$FAKE_HOSTS/lalinux/bin/uname"
: > "$FAKE_HOSTS/lalinux/Library/LaunchAgents/old.disabled"
agent_job lalinux - 1 com.example.crash $'state = spawn scheduled\nruns = 30\nlast exit code = 1'
FLEET_HEALTH_HOSTS=lalinux run --check
[ "$rc" = 0 ] || fail "Linux LaunchAgents exit $rc"
said "| launchagents | ok | OK |"
said "| support_bots | skip | no support-bot-health config on host |"
[ ! -s "$FAKE_HOSTS/lalinux/launchctl.log" ] || fail "Linux called launchctl"

agent_home lamiss
: > "$FAKE_HOSTS/lamiss/Library/LaunchAgents/old.disabled"
FLEET_HEALTH_LAUNCHCTL="$tmp/no-such-launchctl" FLEET_HEALTH_HOSTS=lamiss run --check
[ "$rc" = 0 ] || fail "missing launchctl exits $rc"
said "| launchagents | ok | OK |"
said "| support_bots | skip | no support-bot-health config on host |"
[ ! -s "$FAKE_HOSTS/lamiss/launchctl.log" ] || fail "a missing launchctl was still called"

# A host whose python3 does not run says so, not that every plist lacks a Label.
agent_home lanopy
agent_plist lanopy com.example.healthy.plist com.example.healthy "$tmp/agent-program"
printf '%s\n' '#!/usr/bin/env bash' 'exit 127' > "$FAKE_HOSTS/lanopy/bin/python3"
chmod +x "$FAKE_HOSTS/lanopy/bin/python3"
FLEET_HEALTH_HOSTS=lanopy run
said "python3: cannot read plist files"
if grep -Fq "no Label" "$tmp/out/fleet-health-daily.md"; then fail "a broken python3 reads as a missing Label"; fi

# --- Support-bot health integration (#3071): skipped without config, folded when present, recoverable only when allowed.
sb_home="$FAKE_HOSTS/sbhost"
healthy sbhost
cp "$root/script/support-bot-health.sh" "$sb_home/dotfiles/script/"
cp -R "$root/script/lib" "$sb_home/dotfiles/script/"
mkdir -p "$sb_home/.config/agent-team" "$sb_home/plists"
: > "$sb_home/plists/com.example.bot.plist"
cat > "$sb_home/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list) [ ! -f "$HOME/sb.loaded" ] && printf 'PID Status Label\n' || printf 'PID Status Label\n200 0 com.example.bot\n' ;;
  print) [ -f "$HOME/sb.loaded" ] || exit 113; printf 'state = running\nruns = 1\nlast exit code = 0\n' ;;
  bootstrap) : > "$HOME/sb.loaded"; echo "bootstrapped" >> "$HOME/sb.heal.log" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$sb_home/bin/launchctl"
cat > "$sb_home/.config/agent-team/support-bot-health.json" <<EOF
{"schema":1,"launchagents":[{"label":"com.example.bot","plist":"$sb_home/plists/com.example.bot.plist","require_running":true}]}
EOF
FLEET_HEALTH_HOSTS=sbhost FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --check
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "unloaded support-bot LaunchAgent exits $rc"; }
alerts | grep -Fxq "P1 sbhost support_bots" || { alerts >&2; fail "support-bot fault not folded into fleet health"; }
said "com.example.bot: required LaunchAgent is not loaded"
cp -R "$root/script/lib" "$sb_home/dotfiles/script/"
FLEET_HEALTH_HOSTS=sbhost FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
[ "$rc" = 0 ] || { cat "$tmp/out/fleet-health-daily.md" >&2; fail "support-bot --auto-heal exits $rc"; }
[ "$(wc -l < "$sb_home/sb.heal.log" | tr -d ' ')" = 1 ] || fail "support-bot bootstrap not run exactly once"
said "| support_bots | ok | all configured support-bot checks pass |"

# An auth (escalate) support-bot fault is folded as P1 and never triggers fleet-health-heal.
mkdir -p "$sb_home/logs"
printf 'returned error: 401\n' > "$sb_home/logs/prod.log"
cat > "$sb_home/.config/agent-team/support-bot-health.json" <<EOF
{"schema":1,"logs":[{"name":"prod","path":"$sb_home/logs/prod.log","tail_lines":50}]}
EOF
: > "$sb_home/sb.heal.log"
FLEET_HEALTH_HOSTS=sbhost FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
[ "$rc" = 1 ] || fail "escalate support-bot fault exits $rc"
alerts | grep -Fxq "P1 sbhost support_bots" || fail "escalate support-bot fault missing from alerts"
[ ! -s "$sb_home/sb.heal.log" ] || fail "escalate support-bot fault triggered heal"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert not [h for h in d["heals"] if h["check"]=="support_bots"], d["heals"]' "$tmp/out/fleet-health-daily.json" || fail "escalate support-bot fault entered heals"

# A recoverable support-bot fault whose fingerprint already exhausted heal_attempts does not trigger fleet-health-heal.
cat > "$sb_home/.config/agent-team/support-bot-health.json" <<EOF
{"schema":1,"launchagents":[{"label":"com.example.bot","plist":"$sb_home/plists/com.example.bot.plist","require_running":true}]}
EOF
rm -f "$sb_home/sb.loaded"
mkdir -p "$sb_home/.local/state/agent-team"
python3 -c '
import hashlib, json, socket, sys
host = socket.gethostname().split(".")[0]
fp = hashlib.sha256(f"{host}:launchagent:com.example.bot:unloaded".encode()).hexdigest()[:16]
json.dump({"schema": 1, "active": {}, "heal_attempts": {fp: {"attempted_at": "2026-12-27T00:00:00+08:00", "status": "failed"}}}, open(sys.argv[1], "w"))
' "$sb_home/.local/state/agent-team/support-bot-health-state.json"
: > "$sb_home/sb.heal.log"
FLEET_HEALTH_HOSTS=sbhost FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" run --auto-heal
[ "$rc" = 1 ] || fail "already-attempted support-bot fault exits $rc"
alerts | grep -Fxq "P1 sbhost support_bots" || fail "already-attempted support-bot fault missing from alerts"
[ ! -s "$sb_home/sb.heal.log" ] || fail "already-attempted support-bot fault triggered heal again"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert not [h for h in d["heals"] if h["check"]=="support_bots"], d["heals"]' "$tmp/out/fleet-health-daily.json" || fail "already-attempted support-bot fault entered heals"

# --- Tiered checks (fast, medium, deep), 3-strike SSH debounce and team-audit schema invariants (#3081, #3225).
alert_bin="$tmp/bin/fleet-alert"
alert_log="$tmp/fleet-alerts.jsonl"
printf '#!/usr/bin/env bash\ncat >> "%s"\n' "$alert_log" > "$alert_bin"
chmod +x "$alert_bin"
: > "$alert_log"
tier_state="$tmp/tier-state.json"
rm -f "$tier_state" "$tmp/out/fleet-health-fast.json" "$tmp/out/fleet-health-medium.json"
now_ep=1766800000
fresh_iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1])).astimezone().isoformat(timespec="seconds"))' "$now_ep")
stale_iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1])-1200).astimezone().isoformat(timespec="seconds"))' "$now_ep")

# Tick 1: single transient SSH failure does NOT fire P0 push (debounced as P2 in fast tier).
healthy down_debounce
: > "$f/down_debounce/unreachable"
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$tier_state"
[ "$rc" = 0 ] || fail "fast tick 1 transient SSH failure should not exit 1 (got $rc)"
[ ! -s "$alert_log" ] || { cat "$alert_log" >&2; fail "tick 1 transient SSH failure fired P0 push"; }
grep -Fq '"level": "P2"' "$tmp/out/fleet-health-fast.json" || fail "fast tick 1 should mark SSH as P2 debounced"
grep -Fq 'strike 1/3' "$tmp/out/fleet-health-fast.json" || fail "fast tick 1 should record strike 1/3"

# An intervening medium-tier SSH failure does NOT count as a fast-tier strike.
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier medium --alert --state "$tier_state"
[ ! -s "$alert_log" ] || { cat "$alert_log" >&2; fail "fast + medium SSH failures summed into a P0 push"; }

# Tick 2: 2nd consecutive fast SSH failure is STILL debounced (strike 2/3, exit 0, no P0 push).
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$tier_state"
[ "$rc" = 0 ] || fail "fast tick 2 SSH failure should still be debounced (got $rc)"
[ ! -s "$alert_log" ] || { cat "$alert_log" >&2; fail "tick 2 SSH failure fired P0 push early"; }
grep -Fq '"level": "P2"' "$tmp/out/fleet-health-fast.json" || fail "fast tick 2 should mark SSH as P2 debounced"
grep -Fq 'strike 2/3' "$tmp/out/fleet-health-fast.json" || fail "fast tick 2 should record strike 2/3"

# Tick 3: 3rd consecutive fast SSH failure fires 1 P0 push.
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$tier_state"
[ "$rc" = 1 ] || fail "fast tick 3 SSH failure should exit 1 (got $rc)"
[ "$(wc -l < "$alert_log" | tr -d ' ')" = 1 ] || { cat "$alert_log" >&2; fail "tick 3 should fire 1 P0 push"; }
grep -Fq '"level": "P0"' "$alert_log" || fail "tick 3 alert should be P0"

# Tick 4: deduped (still 1 alert).
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$tier_state"
[ "$(wc -l < "$alert_log" | tr -d ' ')" = 1 ] || fail "tick 4 should dedupe P0 push"

# Regression (#3088): after fast alerts P0 ssh, medium/deep strike 1 on a down host must NOT emit false [RECOVERED] or close the active alert.
healthy down_cross
: > "$f/down_cross/unreachable"
cross_state="$tmp/cross-state.json"
cross_log="$tmp/cross-alerts.jsonl"
cross_bin="$tmp/bin/cross-alert"
printf '#!/usr/bin/env bash\ncat >> "%s"\n' "$cross_log" > "$cross_bin"
chmod +x "$cross_bin"
: > "$cross_log"
FLEET_HEALTH_HOSTS=down_cross FLEET_HEALTH_ALERT_CMD="$cross_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$cross_state"
[ ! -s "$cross_log" ] || fail "cross fast tick 1 fired early"
FLEET_HEALTH_HOSTS=down_cross FLEET_HEALTH_ALERT_CMD="$cross_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$cross_state"
[ ! -s "$cross_log" ] || fail "cross fast tick 2 fired early"
FLEET_HEALTH_HOSTS=down_cross FLEET_HEALTH_ALERT_CMD="$cross_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$cross_state"
[ "$(wc -l < "$cross_log" | tr -d ' ')" = 1 ] || fail "cross fast tick 3 should fire 1 P0"
FLEET_HEALTH_HOSTS=down_cross FLEET_HEALTH_ALERT_CMD="$cross_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier medium --alert --state "$cross_state"
[ "$(wc -l < "$cross_log" | tr -d ' ')" = 1 ] || { cat "$cross_log" >&2; fail "medium strike 1 emitted false recovery or duplicate alert"; }
grep -Fq '"event": "recovery"' "$cross_log" && fail "medium strike 1 emitted false [RECOVERED]"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert len(d["active"])==1, d["active"]' "$cross_state" || fail "medium strike 1 cleared active ssh alert"
FLEET_HEALTH_HOSTS=down_cross FLEET_HEALTH_ALERT_CMD="$cross_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier deep --alert --state "$cross_state"
[ "$(wc -l < "$cross_log" | tr -d ' ')" = 1 ] || { cat "$cross_log" >&2; fail "deep strike 1 emitted false recovery or duplicate alert"; }
grep -Fq '"event": "recovery"' "$cross_log" && fail "deep strike 1 emitted false [RECOVERED]"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert len(d["active"])==1, d["active"]' "$cross_state" || fail "deep strike 1 cleared active ssh alert"
rm -f "$f/down_cross/unreachable"
FLEET_HEALTH_HOSTS=down_cross FLEET_HEALTH_ALERT_CMD="$cross_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$cross_state"
[ "$(wc -l < "$cross_log" | tr -d ' ')" = 2 ] || fail "cross recovery should emit 1 recovery notice"
grep -Fq '"event": "recovery"' "$cross_log" || fail "cross recovery missing recovery event"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["active"]=={}, d["active"]' "$cross_state" || fail "cross recovery did not clear active alert"

# Tick 4: recovered -> 1 recovery notice.
rm -f "$f/down_debounce/unreachable"
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$tier_state"
[ "$rc" = 0 ] || fail "fast recovery tick should exit 0 (got $rc)"
[ "$(wc -l < "$alert_log" | tr -d ' ')" = 2 ] || fail "recovery should emit 1 recovery notice"
grep -Fq '"event": "recovery"' "$alert_log" || fail "missing recovery event"

# Unwritable state path with --alert skips duplicate push alerts and still writes/prints the report.
bad_state="$tmp/state-is-dir"
mkdir -p "$bad_state"
: > "$alert_log"
: > "$f/down_debounce/unreachable"
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$bad_state"
grep -Fq "skipped alerts because state could not be persisted" "$tmp/stderr" || { cat "$tmp/stderr" >&2; fail "unwritable state did not warn about skipped alerts"; }
[ ! -s "$alert_log" ] || fail "unwritable state still sent alerts"
[ -f "$tmp/out/fleet-health-fast.json" ] || fail "unwritable state aborted before writing report"
rm -f "$f/down_debounce/unreachable"

# Telemetry handling in fast tier (fresh ok, stale P2, signed out + exhausted pool P1, corrupt P2).
for th in tel_ok tel_stale tel_bad tel_corrupt; do
  healthy "$th"
  mkdir -p "$f/$th/.local/state/agent-team"
done
printf '{"schema":1,"generated_at":"%s","agy":{"signed_in":true,"pools":{"claude":{"weekly_remaining_pct":50,"five_hour_remaining_pct":40}}},"claude":{"logged_in":true},"orca":{"alive":true}}\n' "$fresh_iso" > "$f/tel_ok/.local/state/agent-team/host-telemetry.json"
printf '{"schema":1,"generated_at":"%s","agy":{"signed_in":true},"claude":{"logged_in":true},"orca":{"alive":true}}\n' "$stale_iso" > "$f/tel_stale/.local/state/agent-team/host-telemetry.json"
printf '{"schema":1,"generated_at":"%s","agy":{"signed_in":false,"pools":{"claude":{"weekly_remaining_pct":0}}},"claude":{"logged_in":false},"orca":{"alive":false}}\n' "$fresh_iso" > "$f/tel_bad/.local/state/agent-team/host-telemetry.json"
printf '{broken' > "$f/tel_corrupt/.local/state/agent-team/host-telemetry.json"
FLEET_HEALTH_HOSTS="tel_ok tel_stale tel_bad tel_corrupt" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --state "$tmp/tel-state.json"
[ "$rc" = 1 ] || fail "tel_bad should make fast tier exit 1"
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "fast tier telemetry checks mismatch"
import json, re, sys
r = json.load(open(sys.argv[1]))
assert r["tier"] == "fast"
by_host = {h["host"]: {c["name"]: c["level"] for c in h["checks"]} for h in r["hosts"]}
assert by_host["tel_ok"]["telemetry"] == "ok", by_host["tel_ok"]
assert by_host["tel_stale"]["telemetry"] == "P2", by_host["tel_stale"]
assert by_host["tel_bad"]["telemetry"] == "P1", by_host["tel_bad"]
assert by_host["tel_bad"]["orca_liveness"] == "P1", by_host["tel_bad"]
assert by_host["tel_corrupt"]["telemetry"] == "P2", by_host["tel_corrupt"]
for h in r["hosts"]:
    assert h["status"] in ("healthy", "degraded")
    for c in h["checks"]:
        assert re.fullmatch(r"[a-z0-9_]+", c["name"]), c
        assert c["level"] in ("ok", "skip", "P0", "P1", "P2"), c
PY

# Medium tier writes fleet-health-medium.json without overwriting fleet-health-daily.json.
daily_before=$(cat "$tmp/out/fleet-health-daily.json")
FLEET_HEALTH_HOSTS=hosta FLEET_HEALTH_DB_PROBE="db.test:5432" run --tier medium --state "$tmp/med-state.json"
[ "$rc" = 0 ] || fail "healthy medium tier exits $rc"
[ "$(cat "$tmp/out/fleet-health-daily.json")" = "$daily_before" ] || fail "medium tier overwrote fleet-health-daily.json"
python3 - "$tmp/out/fleet-health-medium.json" <<'PY' || fail "medium tier schema mismatch"
import json, re, sys
r = json.load(open(sys.argv[1]))
assert r["tier"] == "medium"
checks = {c["name"]: c["level"] for c in r["hosts"][0]["checks"]}
assert set(checks) >= {"ssh", "runners", "toolchain", "db", "worktrees"}, checks
for name, level in checks.items():
    assert re.fullmatch(r"[a-z0-9_]+", name)
    assert level in ("ok", "skip", "P0", "P1", "P2")
PY

# --- agy_auth and claude_auth positive and negative paths (#3077).
export FLEET_HEALTH_USAGE_GATE="$tmp/usage-gate"
# 1. Healthy signed-in hosts: TTY spinner format for agy usage, valid JSON + headroom for claude.
healthy authok
printf '\r⠋ Fetching usage...\rQuota:\nGemini Models          Weekly Limit Remaining     92%%  2027-01-03 10:53 CST\nClaude and GPT models  Five Hour Limit Remaining  88%%  2026-12-27 17:52 CST\n' > "$f/authok/agy.usage.out"
FLEET_HEALTH_HOSTS=authok run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "authok exits $rc"; }
[ -z "$(alerts)" ] || fail "authok has alerts: $(alerts)"
said "| claude_auth | ok | logged in (claude.ai), expires in "
said "headroom 59%, 40%/99% used"
said "| agy_auth | ok | signed in (Google OAuth), gemini wk=92%, claude-gpt 5h=88% |"
no_leak authok

# 2. SSH locked-keychain probes on remote Mac: no keychain stderr + own fresh non-carried reading -> ok.
healthy authkc
printf 'Not signed in.\n' > "$f/authkc/agy.login.out"
echo 1 > "$f/authkc/agy.login.rc"
printf 'Please sign in to view usage.\n' > "$f/authkc/agy.usage.out"
echo 1 > "$f/authkc/agy.usage.rc"
printf '{"loggedIn":false,"authMethod":"claude.ai"}\n' > "$f/authkc/claude.out"
echo 1 > "$f/authkc/claude.rc"
FLEET_HEALTH_HOSTS=authkc run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "ssh keychain-locked host exits $rc"; }
[ -z "$(alerts)" ] || fail "ssh keychain-locked host has alerts: $(alerts)"
said "| agy_auth | ok | ssh locked keychain (not signed in over ssh, agy-signin not unavailable) |"
said "| claude_auth | ok | ssh locked keychain, headroom 59%, 40%/99% used |"
python3 -c 'import json,sys
facts = json.load(open(sys.argv[1]))["hosts"][0]["facts"]
assert facts["agy_auth"]["ssh_keychain_locked"] is True, facts["agy_auth"]
assert facts["agy_auth"]["marked_unavailable"] is False, facts["agy_auth"]
assert facts["claude_auth"]["ssh_keychain_locked"] is True, facts["claude_auth"]
assert "source" not in facts["claude_auth"], facts["claude_auth"]
' "$tmp/out/fleet-health-daily.json" || fail "ssh_keychain_locked fact missing"
no_leak authkc

# 2b. Remote Mac loggedIn: false with same-org-peer: or carried: true reading, and item not found in keychain -> P1.
healthy cpeer
printf '{"loggedIn":false,"authMethod":"claude.ai"}\n' > "$f/cpeer/claude.out"
echo 1 > "$f/cpeer/claude.rc"
printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"source":"same-org-peer:hosta","carried":false}\n' > "$f/cpeer/usage-gate.json"
healthy ccarried
printf '{"loggedIn":false,"authMethod":"claude.ai"}\n' > "$f/ccarried/claude.out"
echo 1 > "$f/ccarried/claude.rc"
printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"source":"ssh:ccarried (keychain)","carried":true}\n' > "$f/ccarried/usage-gate.json"
healthy ckcerr
printf '{"loggedIn":false,"authMethod":"claude.ai"}\n' > "$f/ckcerr/claude.out"
printf 'security: SecKeychainSearchCopyNext: item not found in keychain\n' > "$f/ckcerr/claude.err"
echo 1 > "$f/ckcerr/claude.rc"
healthy ckcempty
printf 'security: SecKeychainSearchCopyNext: item not found in keychain\n' > "$f/ckcempty/claude.err"
echo 1 > "$f/ckcempty/claude.rc"
healthy ckclocked
printf 'security: user interaction is not allowed (keychain locked)\n' > "$f/ckclocked/claude.err"
echo 1 > "$f/ckclocked/claude.rc"
healthy ckclocked_peer
printf 'security: user interaction is not allowed (keychain locked)\n' > "$f/ckclocked_peer/claude.err"
echo 1 > "$f/ckclocked_peer/claude.rc"
printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"source":"same-org-peer:hosta","carried":false}\n' > "$f/ckclocked_peer/usage-gate.json"
healthy clocalout
printf '{"loggedIn":false,"authMethod":"claude.ai"}\n' > "$f/clocalout/claude.out"
echo 1 > "$f/clocalout/claude.rc"
FLEET_HEALTH_HOSTS="cpeer ccarried ckcerr ckcempty ckclocked ckclocked_peer" run --check
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "remote mac keychain edge cases exit $rc"; }
for h in cpeer ccarried ckcerr ckcempty ckclocked_peer; do
  alerts | grep -Fxq "P1 $h claude_auth" || { alerts >&2; fail "$h not P1"; }
done
if alerts | grep -q "ckclocked claude_auth"; then alerts >&2; fail "explicit locked keychain with own fresh reading alerted"; fi
said "logged out (loggedIn=false), same-org-peer reading"
said "logged out (loggedIn=false), carried reading"
said "| claude_auth | P1 | claude credential not found in keychain |"
said "keychain locked, no own fresh reading (same-org-peer reading"
python3 -c 'import json,sys
data = json.load(open(sys.argv[1]))
by = {h["host"]: h for h in data["hosts"]}
for h in ("cpeer", "ccarried", "ckcerr", "ckcempty", "ckclocked_peer"):
    assert by[h]["facts"]["claude_auth"]["ssh_keychain_locked"] is False, (h, by[h]["facts"]["claude_auth"])
assert by["ckclocked"]["facts"]["claude_auth"]["ssh_keychain_locked"] is True, by["ckclocked"]["facts"]["claude_auth"]
valid = {"ok", "skip", "P0", "P1", "P2"}
for h in data["hosts"]:
    for c in h["checks"]:
        assert c["level"] in valid, (h["host"], c)
' "$tmp/out/fleet-health-daily.json" || fail "keychain edge facts or levels wrong"
# Local host with loggedIn: false and its own fresh reading still emits P1.
HOME="$f/clocalout" FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" FLEET_HEALTH_LOCAL_HOST=clocalout FLEET_HEALTH_HOSTS=clocalout run --check
[ "$rc" = 1 ] || fail "local loggedIn:false host exits $rc"
alerts | grep -Fxq "P1 clocalout claude_auth" || { alerts >&2; fail "local loggedIn:false host not P1"; }
said "| claude_auth | P1 | logged out (loggedIn=false)"
python3 -c 'import json,sys
info = json.load(open(sys.argv[1]))["hosts"][0]["facts"]["claude_auth"]
assert info["state"] == "out" and info["ssh_keychain_locked"] is False, info
' "$tmp/out/fleet-health-daily.json" || fail "local loggedIn:false fact wrong"
no_leak keychain-edges

# 3. Actual agy sign-out (marked unavailable by agy-signin) and local sign-out (even unmarked) -> P1.
healthy agymark
: > "$f/agymark/agy.unavailable"
healthy coord
printf 'Not signed in.\n' > "$f/coord/agy.login.out"
echo 1 > "$f/coord/agy.login.rc"
FLEET_HEALTH_HOSTS="agymark coord" run --check
[ "$rc" = 1 ] || fail "agy sign-out hosts exit $rc"
alerts | grep -Fxq "P1 agymark agy_auth" || { alerts >&2; fail "marked agy host missing P1"; }
alerts | grep -Fxq "P1 coord agy_auth" || { alerts >&2; fail "local signed-out agy host missing P1"; }
said "signed out (agy-signin marked unavailable)"
said "| agy_auth | P1 | signed out"

# 4. agy depleted pool (0%) -> P1, low pool (5%) -> P2 warn, missing binary -> P1.
healthy agydep
printf 'Gemini Models\tWeekly Limit Remaining\t0%%\t2027-01-03T02:53:50Z\n' > "$f/agydep/agy.usage.out"
healthy agylow
printf 'Gemini Models\tFive Hour Limit Remaining\t5%%\t2026-12-27T09:53:50Z\n' > "$f/agylow/agy.usage.out"
healthy agymiss
rm -rf "$f/agymiss/bin"; mkdir -p "$f/agymiss/bin"
for t in uname uptime getconf vm_stat df ps gh claude node bun git orca; do ln -s "$tmp/bin/$t" "$f/agymiss/bin/$t"; done
: > "$f/agymiss/isolated"
# Use per-host PATH that omits shared $tmp/bin for hosts marked isolated so missing binaries are actually missing.
cat > "$tmp/ssh-isolated" <<'EOF'
#!/usr/bin/env bash
remote=${*: -1}
set -- "${@:1:$#-1}"
export HOME="$FAKE_HOSTS/${*: -1}"
if [ -f "$HOME/isolated" ]; then
  FLEET_HEALTH_PATH="$HOME/bin:/usr/bin:/bin" bash -c "$remote"
else
  FLEET_HEALTH_PATH="$HOME/bin:$FAKE_HOSTS/../bin:/usr/bin:/bin" bash -c "$remote"
fi
EOF
chmod +x "$tmp/ssh-isolated"
FLEET_HEALTH_SSH="$tmp/ssh-isolated" FLEET_HEALTH_HOSTS="agydep agylow agymiss" run
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "agy degraded trio exits $rc"; }
alerts | grep -Fxq "P1 agydep agy_auth" || { alerts >&2; fail "depleted agy pool not P1"; }
alerts | grep -Fxq "P2 agylow agy_auth" || { alerts >&2; fail "low agy pool not P2"; }
alerts | grep -Fxq "P1 agymiss agy_auth" || { alerts >&2; fail "missing agy binary not P1"; }
said "pool depleted: gemini wk"
said "warn: signed in (Google OAuth), low pool: gemini 5h (5%)"
said "| agy_auth | P1 | agy is not installed |"

# 5. claude_auth warnings: low headroom (<10%), login expiring within 7 days, paused in usage-gate.
soon_iso=$(python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)+d.timedelta(days=3)).strftime("%Y-%m-%dT%H:%M:%S.000Z"))')
past_iso=$(python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)-d.timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%S.000Z"))')
healthy clow
printf '[{"provider":"claude","verdict":"allowed","weekly_used":95.0,"ceiling":99.0,"headroom":4.0}]\n' > "$f/clow/usage-gate.json"
healthy cexp
printf '{"loggedIn":true,"authMethod":"claude.ai","loginExpiresAt":"%s","email":"%s"}\n' "$soon_iso" "$email" > "$f/cexp/claude.out"
healthy cpaused
printf '{"provider":"claude","verdict":"blocked","reason":"paused until 2099-12-31 for %s: owner pause"}\n' "$email" > "$f/cpaused/usage-gate.json"
FLEET_HEALTH_HOSTS="clow cexp cpaused" run
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "claude_auth warn-only fleet exits $rc"; }
alerts | grep -Fxq "P2 clow claude_auth" || { alerts >&2; fail "low headroom not P2"; }
alerts | grep -Fxq "P2 cexp claude_auth" || { alerts >&2; fail "expiring login not P2"; }
alerts | grep -Fxq "P2 cpaused claude_auth" || { alerts >&2; fail "paused claude not P2"; }
said "warn: low headroom 4%"
said "warn: login expires in "
said "warn: paused (paused until 2099"
no_leak claude-warn

# 6. claude_auth failures: missing binary, malformed JSON, loggedIn: false, expired login.
healthy cmiss
rm -rf "$f/cmiss/bin"; mkdir -p "$f/cmiss/bin"
for t in uname uptime getconf vm_stat df ps gh agy node bun git orca; do ln -s "$tmp/bin/$t" "$f/cmiss/bin/$t"; done
: > "$f/cmiss/isolated"
healthy cbadjson
printf '{not-valid-json token=%s %s\n' "$secret" "$email" > "$f/cbadjson/claude.out"
healthy clogout
printf '{"loggedIn":false,"authMethod":"claude.ai","token":"%s"}\n' "$secret" > "$f/clogout/claude.out"
printf '{"provider":"claude","verdict":"unknown","reason":"no reading for %s"}\n' "$email" > "$f/clogout/usage-gate.json"
echo 1 > "$f/clogout/claude.rc"
healthy cexpired
printf '{"loggedIn":true,"authMethod":"claude.ai","loginExpiresAt":"%s"}\n' "$past_iso" > "$f/cexpired/claude.out"
FLEET_HEALTH_SSH="$tmp/ssh-isolated" FLEET_HEALTH_HOSTS="cmiss cbadjson clogout cexpired" run
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "claude_auth fail set exits $rc"; }
alerts | grep -Fxq "P1 cmiss claude_auth" || { alerts >&2; fail "missing claude not P1"; }
alerts | grep -Fxq "P1 cbadjson claude_auth" || { alerts >&2; fail "malformed json not P1"; }
alerts | grep -Fxq "P1 clogout claude_auth" || { alerts >&2; fail "loggedIn false not P1"; }
alerts | grep -Fxq "P1 cexpired claude_auth" || { alerts >&2; fail "expired login not P1"; }
said "| claude_auth | P1 | claude is not installed |"
said "| claude_auth | P1 | malformed claude auth status JSON |"
said "| claude_auth | P1 | logged out (loggedIn=false)"
said "login expired"
if grep -Eq ' --? |–|—' "$tmp/out/fleet-health-daily.md"; then fail "dash used as punctuation in auth report"; fi
no_leak claude-fail

# --- Local host-telemetry.json (#3080): avoids SSH keychain probes, emits P2 telemetry_stale/corrupt, never false P1.
write_telemetry() { # <host> <age_sec> <claude_logged_in> <agy_signed_in> <orca_alive>
  local dir="$FAKE_HOSTS/$1/.local/state/agent-team"
  mkdir -p "$dir"
  python3 - "$dir/host-telemetry.json" "$2" "$3" "$4" "$5" <<'PY'
import json, sys, time
from datetime import datetime, timezone
path, age, c, a, o = sys.argv[1:]
ts = int(time.time() - int(age))
iso = datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
def b(v): return True if v == "true" else False if v == "false" else None
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": ts,
    "agy": {"installed": True, "signed_in": b(a), "pools": {}, "usage_ok": False},
    "claude": {"installed": True, "logged_in": b(c), "auth_method": "claude.ai", "expires_at": None},
    "orca": {"alive": b(o), "version": "1.0.0", "checked_at": iso},
}, open(path, "w"))
PY
}

for host in teleok teleout teleagy telestale telecorrupt telemiss; do healthy "$host"; done
# Fresh telemetry with locked SSH keychain (claude.rc=1) must report ok and never invoke claude CLI.
write_telemetry teleok 60 true true true
echo 1 > "$FAKE_HOSTS/teleok/claude.rc"
printf '#!/usr/bin/env bash\necho called >> "$HOME/claude.called"\nexit 1\n' > "$FAKE_HOSTS/teleok/bin/claude"
chmod +x "$FAKE_HOSTS/teleok/bin/claude"
agents teleok allowed "same-org-peer:hosta" false true ""

# Fresh telemetry reporting claude logged_in=false -> P1 claude and claude_auth.
write_telemetry teleout 60 false true true

# Fresh telemetry reporting agy signed_in=false -> P1 agy and agy_auth.
write_telemetry teleagy 60 true false true

# Stale telemetry (>15m) with logged_in=false and locked SSH keychain -> P2 telemetry_stale, NO false P1!
write_telemetry telestale 1200 false false true
echo 1 > "$FAKE_HOSTS/telestale/claude.rc"
printf '#!/usr/bin/env bash\necho called >> "$HOME/claude.called"\nexit 1\n' > "$FAKE_HOSTS/telestale/bin/claude"
chmod +x "$FAKE_HOSTS/telestale/bin/claude"

# Corrupt telemetry with only a same-org-peer reading -> P2 telemetry_corrupt, P2 claude, P2 claude_auth, P2 agy_auth (peer reading never proves own login).
mkdir -p "$FAKE_HOSTS/telecorrupt/.local/state/agent-team"
printf '{broken %s' "$secret" > "$FAKE_HOSTS/telecorrupt/.local/state/agent-team/host-telemetry.json"
agents telecorrupt allowed "same-org-peer:hosta" false true ""
printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"source":"same-org-peer:hosta","carried":false}\n' > "$FAKE_HOSTS/telecorrupt/usage-gate.json"
echo 1 > "$FAKE_HOSTS/telecorrupt/claude.rc"
printf '#!/usr/bin/env bash\necho called >> "$HOME/claude.called"\nexit 1\n' > "$FAKE_HOSTS/telecorrupt/bin/claude"
chmod +x "$FAKE_HOSTS/telecorrupt/bin/claude"

# Missing telemetry -> skip telemetry, no crash (falls back to #3077 probes).
rm -rf "$FAKE_HOSTS/telemiss/.local/state/agent-team"

FLEET_HEALTH_HOSTS="teleok teleout teleagy telestale telecorrupt telemiss" run
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "telemetry fixture fleet exits $rc"; }
[ ! -e "$FAKE_HOSTS/teleok/claude.called" ] || fail "teleok invoked claude over SSH despite fresh host-telemetry.json"
[ ! -e "$FAKE_HOSTS/telestale/claude.called" ] || fail "telestale invoked claude over SSH despite host-telemetry.json"
[ ! -e "$FAKE_HOSTS/telecorrupt/claude.called" ] || fail "telecorrupt invoked claude over SSH despite host-telemetry.json"
said "telemetry_stale"
said "telemetry_corrupt"
said "telemetry_missing"
said "logged in via host-telemetry"
said "signed in via host-telemetry"
cat > "$tmp/want" <<'EOF'
P1 teleagy agy
P1 teleagy agy_auth
P1 teleout claude
P1 teleout claude_auth
P2 telecorrupt agy_auth
P2 telecorrupt claude
P2 telecorrupt claude_auth
P2 telecorrupt telemetry
P2 telestale agy
P2 telestale agy_auth
P2 telestale claude
P2 telestale claude_auth
P2 telestale telemetry
EOF
alerts > "$tmp/got"
diff "$tmp/want" "$tmp/got" >&2 || fail "telemetry alerts differ from expected"

# Stale telemetry alone exits 0 and passes --check (no P0/P1 false signed_out).
FLEET_HEALTH_HOSTS="telestale telecorrupt telemiss" run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "stale/corrupt/missing telemetry alone exits $rc"; }
[ ! -s "$tmp/stdout" ] || fail "--check printed alerts for stale/corrupt/missing telemetry"

# Every JSON check level must stay strictly within ok|skip|P0|P1|P2.
python3 -c 'import json,sys
allowed = {"ok", "skip", "P0", "P1", "P2"}
report = json.load(open(sys.argv[1]))
for h in report["hosts"]:
    for c in h["checks"]:
        assert c["level"] in allowed, (h["host"], c)' "$tmp/out/fleet-health-daily.json"
no_leak telemetry

# --- 7-day trend summary in Tier 3 fleet-health-daily.md (#3085).
healthy trendhost
echo $((180 * 1048576)) > "$f/trendhost/disk_kb"
printf '{"provider":"claude","verdict":"allowed","weekly_used":50.0,"ceiling":99.0,"headroom":49.0,"source":"ssh:trendhost (keychain)","carried":false}\n' > "$f/trendhost/usage-gate.json"
printf 'Gemini Models\tWeekly Limit Remaining\t80%%\t2027-01-03T02:53:50Z\n' > "$f/trendhost/agy.usage.out"
trend_now=1766800000
trend_missing="$tmp/trend-missing.json"
trend_empty="$tmp/trend-empty.json"
trend_corrupt="$tmp/trend-corrupt.json"
trend_stale="$tmp/trend-stale.json"
trend_state="$tmp/trend-state.json"
rm -f "$trend_missing"
: > "$trend_empty"
printf '{not json\n' > "$trend_corrupt"
python3 - "$trend_stale" "$trend_now" <<'PY'
import json, sys
path, now = sys.argv[1], float(sys.argv[2])
json.dump({
    "schema": 1,
    "active": {},
    "heal_attempts": {},
    "history": [
        {"ts": now - 10 * 86400, "at": "2026-12-17T04:00:00+08:00", "heal_count": 9, "healed_count": 9,
         "hosts": {"trendhost": {"disk_free_gb": 500.0, "claude_weekly_used": 1.0, "agy_pools": {"gemini:wk": 99.0}}}},
    ],
}, open(path, "w"))
PY

# Missing, empty, corrupt, and stale-only history all degrade cleanly to "No prior history.".
for hcase in "missing:$trend_missing" "empty:$trend_empty" "corrupt:$trend_corrupt" "stale:$trend_stale"; do
  label=${hcase%%:*}
  hpath=${hcase#*:}
  FLEET_HEALTH_HOSTS=trendhost FLEET_HEALTH_NOW="$trend_now" run --state "$hpath" --check
  [ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "trend $label history exits $rc"; }
  said "## 7-day trends"
  said "No prior history."
done
[ ! -e "$trend_missing" ] || fail "read-only trend run created missing state file"

# Seed valid rolling history (-2d, -1d) plus a stale -10d entry and confirm delta, burn, recovery counts, quota, and pruning.
python3 - "$trend_state" "$trend_now" <<'PY'
import json, sys
path, now = sys.argv[1], float(sys.argv[2])
json.dump({
    "schema": 1,
    "active": {},
    "heal_attempts": {},
    "history": [
        {"ts": now - 10 * 86400, "at": "2026-12-17T04:00:00+08:00", "heal_count": 7, "healed_count": 7,
         "hosts": {"trendhost": {"disk_free_gb": 999.0, "claude_weekly_used": 1.0, "agy_pools": {"gemini:wk": 100.0}}}},
        {"ts": now - 2 * 86400, "at": "2026-12-25T04:00:00+08:00", "heal_count": 2, "healed_count": 1,
         "hosts": {"trendhost": {"disk_free_gb": 200.0, "claude_weekly_used": 30.0, "agy_pools": {"gemini:wk": 95.0}}}},
        {"ts": now - 1 * 86400, "at": "2026-12-26T04:00:00+08:00", "heal_count": 1, "healed_count": 1,
         "hosts": {"trendhost": {"disk_free_gb": 190.0, "claude_weekly_used": 60.0, "agy_pools": {"gemini:wk": 70.0}}}},
    ],
}, open(path, "w"))
PY
FLEET_HEALTH_HOSTS=trendhost FLEET_HEALTH_NOW="$trend_now" run --state "$trend_state" --auto-heal
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "seeded trend run exits $rc"; }
said "## 7-day trends"
said "3 snapshots over 2.0d. Recovery actions: 3 attempted, 2 succeeded."
said "* trendhost: disk free -20.0 GB (10.0 GB/d burn), claude 50% used (peak 60%, +20%), agy gemini wk 80% left (min 70%)"
if grep -Eq ' --? |–|—|^- ' "$tmp/out/fleet-health-daily.md"; then fail "dash used as punctuation in trend report"; fi
no_leak trend-seeded

# Schema-v1 fleet-health-daily.json stays unchanged (no trends/history keys) and passes team-audit.sh field rules.
python3 - "$tmp/out/fleet-health-daily.json" "$trend_state" "$trend_now" <<'PY' || fail "trend schema or persistence mismatch"
import json, re, sys
report = json.load(open(sys.argv[1]))
state = json.load(open(sys.argv[2]))
now = float(sys.argv[3])
assert report["schema"] == 1
assert "trends" not in report and "history" not in report, sorted(report)
assert report["status"] in ("healthy", "degraded") and report["hosts"]
for row in report["hosts"]:
    assert re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._@-]*", row["host"])
    assert row["status"] in ("healthy", "degraded") and row["checks"]
    for c in row["checks"]:
        assert re.fullmatch(r"[a-z0-9_]+", c["name"])
        assert c["level"] in ("ok", "skip", "P0", "P1", "P2")
hist = state.get("history")
assert isinstance(hist, list) and len(hist) == 3, hist
assert all(e["ts"] >= now - 7 * 86400 for e in hist), hist
assert hist[-1]["ts"] == now and hist[-1]["hosts"]["trendhost"]["disk_free_gb"] == 180.0, hist[-1]
assert "email" not in json.dumps(hist) and "PLANTEDSECRET" not in json.dumps(hist)
PY

# Fast tier never appends partial snapshots to rolling 7-day history or prints ## 7-day trends.
FLEET_HEALTH_HOSTS=trendhost FLEET_HEALTH_NOW="$((trend_now + 300))" run --tier fast --state "$trend_state"
[ "$rc" = 0 ] || fail "fast tier with trend state exits $rc"
if grep -Fq "## 7-day trends" "$tmp/out/fleet-health-fast.md"; then fail "fast tier should not render 7-day trends"; fi
python3 -c 'import json,sys; h=json.load(open(sys.argv[1]))["history"]; assert len(h)==3, h' "$trend_state" || fail "fast tier appended to deep history"

# --- ai_quota row integration and fleet-health-heal ai_quota (#3074).
aiq_home="$FAKE_HOSTS/aiqhost"
healthy aiqhost
cp "$root/script/support-bot-health.sh" "$aiq_home/dotfiles/script/"
cp -R "$root/script/lib" "$aiq_home/dotfiles/script/"
aiq_future=$(python3 -c 'import time; print(int(time.time()) + 3600)')
aiq_iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1]), datetime.timezone.utc).isoformat(timespec="seconds"))' "$aiq_future")
cat > "$tmp/aiq-usage-gate" <<'EOF'
#!/usr/bin/env bash
python3 - "$FAKE_HOSTS/aiqhost/aiq-show.json" "${USAGE_GATE_RUNTIME_PAUSES:-}" <<'PY'
import json, os, sys
rows = json.load(open(sys.argv[1]))
rp = sys.argv[2]
pauses = {}
if rp and os.path.isfile(rp):
    for p in json.load(open(rp)).get("pauses", []):
        pauses[p["provider"]] = p
for r in rows:
    if r["provider"] in pauses:
        r["verdict"] = "blocked"
        r["paused"] = True
        r["runtime_pause"] = True
        r["source"] = rp
        r["reason"] = f"paused until {pauses[r['provider']]['until']}"
print(json.dumps(rows))
PY
EOF
chmod +x "$tmp/aiq-usage-gate"
export SUPPORT_BOT_HEALTH_USAGE_GATE="$tmp/aiq-usage-gate"
export USAGE_GATE_RUNTIME_PAUSES="$tmp/aiq-runtime-pauses.json"
# Healthy ai_quota
cat > "$aiq_home/aiq-show.json" <<EOF
[
  {"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"accounts":1},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":20.0,"ceiling":90.0,"headroom":70.0}
]
EOF
FLEET_HEALTH_HOSTS=aiqhost run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "aiqhost healthy exits $rc"; }
said "| ai_quota | ok |"
# Exhausted with reset -> auto-healed via fleet-health-heal.sh ai_quota; once handled by active runtime pause,
# fleet-health-check reports ai_quota as ok (paused_handled) and exits 0 instead of staying P1 until reset.
rm -f "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$aiq_home/aiq-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":99.0,"ceiling":99.0,"resets_at":$aiq_future,"resets_at_iso":"$aiq_iso"},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":20.0,"ceiling":95.0,"headroom":75.0}
]
EOF
FLEET_HEALTH_HOSTS=aiqhost run --auto-heal
[ "$rc" = 0 ] || { cat "$tmp/out/fleet-health-daily.md" >&2; fail "aiqhost handled runtime pause should exit 0, got $rc"; }
said "| ai_quota | ok |"
said "paused_handled"
[ -f "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "fleet-health-heal ai_quota did not write runtime pauses"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); hs=[h for h in d["heals"] if h["check"]=="ai_quota"]; assert hs and hs[0]["status"]=="healed", d["heals"]' "$tmp/out/fleet-health-daily.json" || fail "ai_quota heal not marked healed"
# Second check with active runtime pause already on disk stays ok exit 0.
FLEET_HEALTH_HOSTS=aiqhost run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "already-paused pool kept fleet-health-check at P1 exit $rc"; }
# Exhausted with NO reset -> P1, NOT sent to fleet-health-heal
rm -f "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$aiq_home/aiq-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":100.0,"ceiling":99.0},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":20.0,"ceiling":90.0,"headroom":70.0}
]
EOF
FLEET_HEALTH_HOSTS=aiqhost run --auto-heal
[ "$rc" = 1 ] || fail "aiqhost no-reset exits $rc"
[ ! -e "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "no-reset ai_quota wrote runtime pause"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert not [h for h in d["heals"] if h["check"]=="ai_quota"], d["heals"]' "$tmp/out/fleet-health-daily.json" || fail "no-reset ai_quota entered heals"
# All pools exhausted -> P0
cat > "$aiq_home/aiq-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":100.0,"ceiling":99.0},
  {"provider":"antigravity/gemini-pro","verdict":"blocked","weekly_used":100.0,"ceiling":90.0}
]
EOF
FLEET_HEALTH_HOSTS=aiqhost run --check
[ "$rc" = 1 ] || fail "aiqhost all exhausted exits $rc"
alerts | grep -Fxq "P0 aiqhost ai_quota" || { alerts >&2; fail "aiqhost all exhausted must be P0"; }
# support_bots row does not duplicate ai_quota faults
mkdir -p "$aiq_home/.config/agent-team"
cat > "$aiq_home/.config/agent-team/support-bot-health.json" <<EOF
{"schema":1,"ai_quota":{"enabled":true}}
EOF
FLEET_HEALTH_HOSTS=aiqhost run --check
said "| support_bots | ok |"
unset SUPPORT_BOT_HEALTH_USAGE_GATE USAGE_GATE_RUNTIME_PAUSES

# --- Tier 1 fast publishes per-host antigravity-quota.json and auto-syncs agy-unavailable (#3082).
ug_state="$tmp/ug-state-t1"
agy_sync_log="$tmp/agy-sync.log"
cat > "$tmp/agy-signin-t1" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' "\${1:-}" "\${2:-}" >> "$agy_sync_log"
exit 0
EOF
chmod +x "$tmp/agy-signin-t1"
write_agy_telemetry() { # <host> <age_sec> <signed_in> <claude_wk> <gemini_wk>
  local dir="$FAKE_HOSTS/$1/.local/state/agent-team"
  mkdir -p "$dir"
  python3 - "$dir/host-telemetry.json" "$2" "$3" "$4" "$5" <<'PY'
import json, sys, time
from datetime import datetime, timezone
path, age, signed, c_wk, g_wk = sys.argv[1:]
ts = int(time.time() - int(age))
iso = datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
fut = datetime.fromtimestamp(ts + 3 * 86400, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": ts,
    "agy": {
        "installed": True,
        "signed_in": signed == "true",
        "pools": {
            "claude": {"weekly_remaining_pct": float(c_wk), "weekly_resets_at": fut},
            "gemini-pro": {"weekly_remaining_pct": float(g_wk), "weekly_resets_at": fut},
        },
        "usage_ok": True,
    },
    "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai", "expires_at": None},
    "orca": {"alive": True, "version": "1.0.0", "checked_at": iso},
}, open(path, "w"))
PY
}
for host in t1in t1out t1stale; do healthy "$host"; done
write_agy_telemetry t1in 60 true 99 75
write_agy_telemetry t1out 60 false 0 0
write_agy_telemetry t1stale 1200 false 0 0
rm -f "$agy_sync_log"
rm -rf "$ug_state"
USAGE_GATE_STATE="$ug_state" FLEET_HEALTH_AGY_SIGNIN="$tmp/agy-signin-t1" FLEET_HEALTH_HOSTS="t1in t1out t1stale" run --tier fast
[ -f "$ug_state/hosts/t1in/antigravity-quota.json" ] || fail "Tier 1 did not publish t1in antigravity-quota.json"
[ -f "$ug_state/hosts/t1out/antigravity-quota.json" ] || fail "Tier 1 did not publish t1out antigravity-quota.json"
[ ! -e "$ug_state/hosts/t1stale/antigravity-quota.json" ] || fail "Tier 1 must not publish stale antigravity-quota.json"
python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
assert d["schema"] == 1 and d["agy"]["signed_in"] is True
assert d["agy"]["pools"]["claude"]["weekly_remaining_pct"] == 99
assert d["agy"]["pools"]["gemini-pro"]["weekly_remaining_pct"] == 75
d_out = json.load(open(sys.argv[2]))
assert d_out["agy"]["signed_in"] is False
assert d_out["agy"]["pools"]["claude"]["weekly_remaining_pct"] == 0' \
  "$ug_state/hosts/t1in/antigravity-quota.json" "$ug_state/hosts/t1out/antigravity-quota.json" || fail "published antigravity-quota.json payload mismatch"
grep -Fxq "clear t1in" "$agy_sync_log" || { cat "$agy_sync_log" >&2; fail "Tier 1 did not clear t1in"; }
grep -Fxq "mark t1out" "$agy_sync_log" || { cat "$agy_sync_log" >&2; fail "Tier 1 did not mark t1out"; }
! grep -q "t1stale" "$agy_sync_log" || { cat "$agy_sync_log" >&2; fail "Tier 1 must not mark/clear stale host"; }

# --- Linux Postgres/systemd telemetry, Orca app/peer liveness P1, and Tier 1 fleet-watch heartbeat (#3083).
# 1. Dead Orca.app (including Agents-only survivor) and unreachable peers (real env rows have no status field) emit P1.
for oh in orca_dead orca_agents_only orca_peer_down orca_peer_notok orca_peer_exit orca_peer_timeout orca_peer_err orca_ok_host orca_linux_skip orca_linux_dead orca_linux_alive; do
  healthy "$oh"
done
printf '%s\n' "1 0 /sbin/launchd" > "$f/orca_dead/ps"
printf '%s\n' \
  "1 0 /sbin/launchd" \
  "80094 1 $f/orca_agents_only/Library/Application Support/orca/daemon-host/macos/terminal-host-abc/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --socket x" \
  "80095 1 /Applications/Orca.app/Contents/MacOS/orca-process-query" \
  > "$f/orca_agents_only/ps"
printf '{"ok":true,"result":{"environments":[{"id":"env-1","name":"peer-a","status":"disconnected"}]}}\n' > "$f/orca_peer_down/envs.json"
printf '{"ok":true,"result":{"environments":[{"id":"env-1","name":"peer-a"}]}}\n' > "$f/orca_peer_notok/envs.json"
printf '{"ok":false,"error":"offline"}\n' > "$f/orca_peer_notok/peer.peer-a.json"
printf '{"ok":true,"result":{"environments":[{"id":"env-1","name":"peer-a"}]}}\n' > "$f/orca_peer_exit/envs.json"
echo 1 > "$f/orca_peer_exit/peer.peer-a.rc"
printf '{"ok":true,"result":{"environments":[{"id":"env-1","name":"peer-a"}]}}\n' > "$f/orca_peer_timeout/envs.json"
echo 5 > "$f/orca_peer_timeout/peer.peer-a.sleep"
echo 1 > "$f/orca_peer_err/envs.rc"
printf '{"ok":true,"result":{"environments":[{"id":"env-1","name":"peer-a","pairedDeviceId":"dev-1","endpoints":[]}]}}\n' > "$f/orca_ok_host/envs.json"
printf '{"ok":true,"result":{"terminals":[],"truncated":false}}\n' > "$f/orca_ok_host/peer.peer-a.json"
# Linux Orca liveness: quiet host skips, deployed ~/.orca/server/releases without live orcad is P1, live orcad is ok.
for lh in orca_linux_skip orca_linux_dead orca_linux_alive; do
  printf '#!/usr/bin/env bash\necho Linux\n' > "$f/$lh/bin/uname"
  chmod +x "$f/$lh/bin/uname"
  printf '%s\n' "1 0 /sbin/init" > "$f/$lh/ps"
done
mkdir -p "$f/orca_linux_dead/.orca/server/releases/1.4.323"
mkdir -p "$f/orca_linux_alive/.orca-remote/orcad-1.4.323"
echo "200 1 /home/u/.orca-remote/orcad-1.4.323/orcad --listen" >> "$f/orca_linux_alive/ps"
FLEET_ORCA_PEER_TIMEOUT=1 FLEET_HEALTH_HOSTS="orca_dead orca_agents_only orca_peer_down orca_peer_notok orca_peer_exit orca_peer_timeout orca_peer_err orca_ok_host orca_linux_skip orca_linux_dead orca_linux_alive" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --state "$tmp/orca3083-state.json"
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "dead orca / disconnected peer fast tier exits $rc"; }
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "orca liveness/peer fast tier checks mismatch"
import json, sys
allowed = {"ok", "skip", "P0", "P1", "P2"}
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
assert by["orca_dead"]["orca_liveness"]["level"] == "P1", by["orca_dead"]["orca_liveness"]
assert "Orca dead" in by["orca_dead"]["orca_liveness"]["detail"], by["orca_dead"]["orca_liveness"]
assert by["orca_agents_only"]["orca_liveness"]["level"] == "P1", by["orca_agents_only"]["orca_liveness"]
assert "Orca dead" in by["orca_agents_only"]["orca_liveness"]["detail"], by["orca_agents_only"]["orca_liveness"]
assert by["orca_peer_down"]["orca_liveness"]["level"] == "P1", by["orca_peer_down"]["orca_liveness"]
assert "peer-a" in by["orca_peer_down"]["orca_liveness"]["detail"], by["orca_peer_down"]["orca_liveness"]
assert by["orca_peer_notok"]["orca_liveness"]["level"] == "P1", by["orca_peer_notok"]["orca_liveness"]
assert "terminal_list_not_ok" in by["orca_peer_notok"]["orca_liveness"]["detail"], by["orca_peer_notok"]["orca_liveness"]
assert by["orca_peer_exit"]["orca_liveness"]["level"] == "P1", by["orca_peer_exit"]["orca_liveness"]
assert "terminal_list_exit_1" in by["orca_peer_exit"]["orca_liveness"]["detail"], by["orca_peer_exit"]["orca_liveness"]
assert by["orca_peer_timeout"]["orca_liveness"]["level"] == "P1", by["orca_peer_timeout"]["orca_liveness"]
assert "terminal_list_timeout" in by["orca_peer_timeout"]["orca_liveness"]["detail"], by["orca_peer_timeout"]["orca_liveness"]
assert by["orca_peer_err"]["orca_liveness"]["level"] == "P1", by["orca_peer_err"]["orca_liveness"]
assert by["orca_ok_host"]["orca_liveness"]["level"] == "ok", by["orca_ok_host"]["orca_liveness"]
assert by["orca_linux_skip"]["orca_liveness"]["level"] == "ok", by["orca_linux_skip"]["orca_liveness"]
assert by["orca_linux_dead"]["orca_liveness"]["level"] == "P1", by["orca_linux_dead"]["orca_liveness"]
assert "no live orcad process" in by["orca_linux_dead"]["orca_liveness"]["detail"], by["orca_linux_dead"]["orca_liveness"]
assert by["orca_linux_alive"]["orca_liveness"]["level"] == "ok", by["orca_linux_alive"]["orca_liveness"]
for h in r["hosts"]:
    for c in h["checks"]:
        assert c["level"] in allowed, (h["host"], c)
PY

# Same dead Orca / disconnected peer P1 behavior in deep tier (and expected peers check).
FLEET_ORCA_EXPECTED_PEERS="peer-a,peer-missing" FLEET_HEALTH_HOSTS="orca_ok_host" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --state "$tmp/orca3083-expected-state.json"
[ "$rc" = 1 ] || fail "missing expected peer should exit 1"
grep -Fq "peer-missing" "$tmp/out/fleet-health-fast.md" || fail "missing expected peer not named"
grep -Fq "missing_from_environment_list" "$tmp/out/fleet-health-fast.md" || fail "missing expected peer reason absent"

FLEET_HEALTH_HOSTS="orca_dead orca_agents_only orca_peer_notok orca_ok_host" FLEET_HEALTH_NOW="$now_ep" \
  run --state "$tmp/orca3083-deep-state.json"
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "dead orca / disconnected peer deep tier exits $rc"; }
alerts | grep -Fxq "P1 orca_dead orca_liveness" || { alerts >&2; fail "deep tier missed dead Orca.app"; }
alerts | grep -Fxq "P1 orca_agents_only orca_liveness" || { alerts >&2; fail "deep tier missed Agents-only dead Orca.app"; }
alerts | grep -Fxq "P1 orca_peer_notok orca_liveness" || { alerts >&2; fail "deep tier missed unreachable peer"; }
if alerts | grep -q "orca_ok_host orca_liveness"; then alerts >&2; fail "healthy Orca host alerted"; fi

# 2. Linux Postgres (pg_isready, >90% connection slots, PG data disk free) and systemd unit health thresholds.
write_pg_telemetry() { # <host> <ready> <conn_pct> <disk_gb> <systemd_ok>
  local dir="$FAKE_HOSTS/$1/.local/state/agent-team"
  mkdir -p "$dir"
  python3 - "$dir/host-telemetry.json" "$now_ep" "$2" "$3" "$4" "$5" <<'PY'
import json, sys
from datetime import datetime, timezone
path, now_s, ready, conn_pct, disk_gb, sd_ok = sys.argv[1:]
ts = int(float(now_s) - 60)
iso = datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
is_ready = ready == "true"
pct = float(conn_pct) if conn_pct != "none" else None
dgb = float(disk_gb)
ok_flag = sd_ok == "true"
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": ts,
    "agy": {"installed": True, "signed_in": True, "pools": {}, "usage_ok": False},
    "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai", "expires_at": None},
    "orca": {"alive": True, "version": "1.0.0", "checked_at": iso},
    "postgres": {
        "enabled": True,
        "ready": is_ready,
        "pg_isready_rc": 0 if is_ready else 2,
        "numbackends": int(pct) if pct is not None else None,
        "max_connections": 100 if pct is not None else None,
        "conn_used_pct": pct,
        "conn_ok": pct is not None,
        "disk_ok": True,
        "disk_free_kb": int(dgb * 1048576),
        "disk_free_gb": dgb,
    },
    "systemd": {
        "available": True,
        "ok": ok_flag,
        "units": [{"unit": "dotfiles-host-telemetry.timer", "scope": "user", "active": "active" if ok_flag else "inactive", "ok": ok_flag}],
    },
}, open(path, "w"))
PY
}

for pgh in pg_ok pg_high pg_down pg_fulldisk sd_bad; do healthy "$pgh"; done
write_pg_telemetry pg_ok true 25 200 true
write_pg_telemetry pg_high true 95 200 true
write_pg_telemetry pg_down false none 200 true
write_pg_telemetry pg_fulldisk true 20 40 true
write_pg_telemetry sd_bad true 20 200 false
FLEET_HEALTH_HOSTS="pg_ok pg_high pg_down pg_fulldisk sd_bad" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --state "$tmp/pg3083-state.json"
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "postgres/systemd fixture exits $rc"; }
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "postgres/systemd fast tier checks mismatch"
import json, sys
allowed = {"ok", "skip", "P0", "P1", "P2"}
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
assert by["pg_ok"]["postgres"]["level"] == "ok", by["pg_ok"]["postgres"]
assert by["pg_ok"]["systemd"]["level"] == "ok", by["pg_ok"]["systemd"]
assert by["pg_high"]["postgres"]["level"] == "P1", by["pg_high"]["postgres"]
assert "95%" in by["pg_high"]["postgres"]["detail"], by["pg_high"]["postgres"]
assert by["pg_down"]["postgres"]["level"] == "P1", by["pg_down"]["postgres"]
assert "pg_isready failed" in by["pg_down"]["postgres"]["detail"], by["pg_down"]["postgres"]
assert by["pg_fulldisk"]["postgres"]["level"] == "P0", by["pg_fulldisk"]["postgres"]
assert by["sd_bad"]["systemd"]["level"] == "P1", by["sd_bad"]["systemd"]
for h in r["hosts"]:
    for c in h["checks"]:
        assert c["level"] in allowed, (h["host"], c)
PY

# 3. Tier 1 fleet-watch.log 15-minute heartbeat check.
fw_fresh=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1])-300, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$now_ep")
fw_stale=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1])-1200, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$now_ep")
for fwh in fw_ok fw_stale fw_nopass fw_miss fw_skip fw_noncoord fw_rotated fw_unreadable; do
  healthy "$fwh"
  mkdir -p "$f/$fwh/.orca/logs" "$f/$fwh/agent-state"
done
echo "$fw_fresh pass ok 3.0s; live=1" > "$f/fw_ok/.orca/logs/fleet-watch.log"
printf '%s pass ok 3.0s; live=1\n%s pass killed 280.0s; phases stall=1\n' "$fw_stale" "$fw_fresh" > "$f/fw_stale/.orca/logs/fleet-watch.log"
echo "$fw_fresh ALERT no pass ok here" > "$f/fw_nopass/.orca/logs/fleet-watch.log"
printf 'coordinator coord\n' > "$f/fw_miss/agent-state/coordinator.conf"
printf 'coordinator otherhost\n' > "$f/fw_noncoord/agent-state/coordinator.conf"
echo "$fw_stale pass ok 3.0s; live=1" > "$f/fw_noncoord/.orca/logs/fleet-watch.log"
echo "$fw_stale pass ok 3.0s; live=1" > "$f/fw_noncoord/.orca/logs/fleet-watch.log.1"
echo "$fw_fresh pass ok 3.0s; live=1" > "$f/fw_rotated/.orca/logs/fleet-watch.log.1"
: > "$f/fw_rotated/.orca/logs/fleet-watch.log"
echo "$fw_fresh pass ok 3.0s; live=1" > "$f/fw_unreadable/.orca/logs/fleet-watch.log"
chmod 000 "$f/fw_unreadable/.orca/logs/fleet-watch.log"
FLEET_HEALTH_HOSTS="fw_ok fw_stale fw_nopass fw_miss fw_skip fw_noncoord fw_rotated" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --state "$tmp/fw3083-state.json"
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "fleet-watch heartbeat fixture exits $rc"; }
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "fleet-watch heartbeat checks mismatch"
import json, sys
allowed = {"ok", "skip", "P0", "P1", "P2"}
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
assert by["fw_ok"]["fleet_watch"]["level"] == "ok", by["fw_ok"]["fleet_watch"]
assert by["fw_stale"]["fleet_watch"]["level"] == "P1", by["fw_stale"]["fleet_watch"]
assert by["fw_nopass"]["fleet_watch"]["level"] == "P1", by["fw_nopass"]["fleet_watch"]
assert by["fw_miss"]["fleet_watch"]["level"] == "P1", by["fw_miss"]["fleet_watch"]
assert "missing" in by["fw_miss"]["fleet_watch"]["detail"], by["fw_miss"]["fleet_watch"]
assert by["fw_skip"]["fleet_watch"]["level"] == "skip", by["fw_skip"]["fleet_watch"]
assert by["fw_noncoord"]["fleet_watch"]["level"] == "skip", by["fw_noncoord"]["fleet_watch"]
assert by["fw_rotated"]["fleet_watch"]["level"] == "ok", by["fw_rotated"]["fleet_watch"]
for h in r["hosts"]:
    for c in h["checks"]:
        assert c["level"] in allowed, (h["host"], c)
PY
if [ "$(id -u)" -ne 0 ]; then
  FLEET_HEALTH_HOSTS=fw_unreadable FLEET_HEALTH_NOW="$now_ep" \
    run --tier fast --state "$tmp/fw3083-unreadable-state.json"
  [ "$rc" = 1 ] || fail "unreadable fleet-watch.log exits $rc"
  python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "unreadable fleet-watch.log detail mismatch"
import json, sys
r = json.load(open(sys.argv[1]))
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["fleet_watch"]
assert chk["level"] == "P1", chk
assert "unreadable" in chk["detail"] and "no pass ok" not in chk["detail"], chk
PY
fi
chmod 644 "$f/fw_unreadable/.orca/logs/fleet-watch.log"

# --- Issue #3084: Medium-tier repo_hygiene (dirty/detached/behind/locks) and claude_auth unread accounts.
real_git=$(command -v git)
setup_real_repo() { # <host> <repo_subpath>
  local h=$1 sub=$2
  local rdir="$f/$h/$sub" origin="$f/$h/${sub}-origin.git"
  rm -rf "$rdir" "$origin"
  "$real_git" init --bare -b main "$origin" >/dev/null 2>&1
  "$real_git" init -b main "$rdir" >/dev/null 2>&1
  "$real_git" -C "$rdir" config user.email test@example.test
  "$real_git" -C "$rdir" config user.name test
  echo "v1" > "$rdir/file.txt"
  "$real_git" -C "$rdir" add file.txt >/dev/null 2>&1
  "$real_git" -C "$rdir" commit -m init >/dev/null 2>&1
  "$real_git" -C "$rdir" remote add origin "$origin" >/dev/null 2>&1
  "$real_git" -C "$rdir" push -u origin main >/dev/null 2>&1
  # Wrapper around real git to prove --no-optional-locks is passed and no destructive command ever runs.
  cat > "$f/$h/bin/git" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$f/$h/git.argv.log"
exec "$real_git" "\$@"
EOF
  chmod +x "$f/$h/bin/git"
}

rh_now=1766800000
rh_old=$((rh_now - 2700))   # 45m old (>30m)
rh_fresh=$((rh_now - 300))  # 5m old (<=30m)
rh_touch() { python3 -c 'import os,sys; os.utime(sys.argv[1], (float(sys.argv[2]), float(sys.argv[2])))' "$1" "$2"; }

for rhh in rh_clean rh_dirty rh_detach rh_behind rh_idxlk rh_freshlk rh_corrupt rh_sidecar rh_held rh_livepid rh_deadpid rh_statelk rh_dirlk rh_nogit; do
  healthy "$rhh"
  mkdir -p "$f/$rhh/.local/state/agent-team" "$f/$rhh/.claude/state"
done

setup_real_repo rh_clean repo
setup_real_repo rh_dirty repo
echo "uncommitted" >> "$f/rh_dirty/repo/file.txt"

setup_real_repo rh_detach repo
"$real_git" -C "$f/rh_detach/repo" checkout --detach HEAD >/dev/null 2>&1

setup_real_repo rh_behind repo
# Advance origin/main by 2 commits from a scratch clone, then fetch without fast-forwarding checkout.
rh_scratch="$tmp/rh_behind_scratch"
"$real_git" clone "$f/rh_behind/repo-origin.git" "$rh_scratch" >/dev/null 2>&1
"$real_git" -C "$rh_scratch" config user.email test@example.test
"$real_git" -C "$rh_scratch" config user.name test
echo "v2" >> "$rh_scratch/file.txt" && "$real_git" -C "$rh_scratch" commit -am c2 >/dev/null 2>&1
echo "v3" >> "$rh_scratch/file.txt" && "$real_git" -C "$rh_scratch" commit -am c3 >/dev/null 2>&1
"$real_git" -C "$rh_scratch" push origin main >/dev/null 2>&1
"$real_git" -C "$f/rh_behind/repo" fetch origin >/dev/null 2>&1

setup_real_repo rh_idxlk repo
: > "$f/rh_idxlk/repo/.git/index.lock"
rh_touch "$f/rh_idxlk/repo/.git/index.lock" "$rh_old"

setup_real_repo rh_freshlk repo
: > "$f/rh_freshlk/repo/.git/index.lock"
rh_touch "$f/rh_freshlk/repo/.git/index.lock" "$rh_fresh"
: > "$f/rh_freshlk/.local/state/agent-team/fresh-job.lock"
rh_touch "$f/rh_freshlk/.local/state/agent-team/fresh-job.lock" "$rh_fresh"

setup_real_repo rh_corrupt repo
printf 'corrupt-head-not-a-ref\n' > "$f/rh_corrupt/repo/.git/HEAD"

# Permanent *.json.lock sidecar and antigravity-switch.lock (empty, unheld, old mtime) -> must NOT flag.
setup_real_repo rh_sidecar repo
mkdir -p "$f/rh_sidecar/.claude/state/usage-gate"
: > "$f/rh_sidecar/.claude/state/fleet-watch.state.json.lock"
rh_touch "$f/rh_sidecar/.claude/state/fleet-watch.state.json.lock" "$((rh_now - 86400 * 3))"
: > "$f/rh_sidecar/.local/state/agent-team/fleet-health-state.json.lock"
rh_touch "$f/rh_sidecar/.local/state/agent-team/fleet-health-state.json.lock" "$((rh_now - 86400 * 3))"
: > "$f/rh_sidecar/.claude/state/usage-gate/antigravity-switch.lock"
rh_touch "$f/rh_sidecar/.claude/state/usage-gate/antigravity-switch.lock" "$((rh_now - 86400 * 3))"
cp "$root/.gitignore" "$f/rh_sidecar/repo/.gitignore"
"$real_git" -C "$f/rh_sidecar/repo" add .gitignore >/dev/null 2>&1
"$real_git" -C "$f/rh_sidecar/repo" commit -m gitignore >/dev/null 2>&1
"$real_git" -C "$f/rh_sidecar/repo" push origin main >/dev/null 2>&1
mkdir -p "$f/rh_sidecar/repo/arch/bin"
printf 'partial-archive' > "$f/rh_sidecar/repo/arch/bin/.new.tar.gz"

# Actively-held permanent *.json.lock sidecar AND actively flock-held non-sidecar lock (old mtime) -> must NOT flap P2!
setup_real_repo rh_held repo
: > "$f/rh_held/.claude/state/fleet-watch.state.json.lock"
rh_touch "$f/rh_held/.claude/state/fleet-watch.state.json.lock" "$((rh_now - 86400 * 2))"
: > "$f/rh_held/.local/state/agent-team/active-flock.lock"
rh_touch "$f/rh_held/.local/state/agent-team/active-flock.lock" "$((rh_now - 7200))"
python3 - "$f/rh_held/.claude/state/fleet-watch.state.json.lock" "$f/rh_held/.local/state/agent-team/active-flock.lock" "$tmp/rh_held.ready" <<'PY' &
import fcntl, os, sys, time
fds = []
for p in sys.argv[1:3]:
    fd = os.open(p, os.O_RDWR)
    fcntl.flock(fd, fcntl.LOCK_EX)
    fds.append(fd)
open(sys.argv[3], "w").write("ready")
time.sleep(30)
PY
rh_holder_pid=$!
for _ in $(seq 1 50); do [ -f "$tmp/rh_held.ready" ] && break; sleep 0.05; done

# Live PID lock (even >30m old, e.g. long wrap-up.sh round) -> must NOT flag.
setup_real_repo rh_livepid repo
printf '%s\n' "$$" > "$f/rh_livepid/.local/state/agent-team/wrap-up-daily.lock"
rh_touch "$f/rh_livepid/.local/state/agent-team/wrap-up-daily.lock" "$((rh_now - 7200))"

# Dead PID lock -> MUST flag P2.
setup_real_repo rh_deadpid repo
printf '999999\n' > "$f/rh_deadpid/.local/state/agent-team/wrap-up-daily.lock"
rh_touch "$f/rh_deadpid/.local/state/agent-team/wrap-up-daily.lock" "$rh_fresh"

# Stale non-sidecar lock file (>30m old) -> MUST flag P2.
setup_real_repo rh_statelk repo
: > "$f/rh_statelk/.local/state/agent-team/stale-job.lock"
rh_touch "$f/rh_statelk/.local/state/agent-team/stale-job.lock" "$rh_old"

# Stale lock dir (>30m old) -> MUST flag P2.
setup_real_repo rh_dirlk repo
mkdir -p "$f/rh_dirlk/.local/state/agent-team/old-dir.lock"
rh_touch "$f/rh_dirlk/.local/state/agent-team/old-dir.lock" "$rh_old"

# Missing git binary with 2 repos configured -> ONE git missing alert (not two).
setup_real_repo rh_nogit repo
setup_real_repo rh_nogit repo2
rm -f "$f/rh_nogit/bin/git"

echo '{"hosts":["rh_clean"],"repos":["~/repo","~/repo2"]}' > "$tmp/rh-config.json"
FLEET_HEALTH_CONFIG="$tmp/rh-config.json" \
  FLEET_HEALTH_HOSTS="rh_clean rh_dirty rh_detach rh_behind rh_idxlk rh_freshlk rh_corrupt rh_sidecar rh_held rh_livepid rh_deadpid rh_statelk rh_dirlk" \
  FLEET_HEALTH_NOW="$rh_now" \
  run --tier medium --state "$tmp/rh3084-state.json"
kill "$rh_holder_pid" 2>/dev/null || true
wait "$rh_holder_pid" 2>/dev/null || true
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3084 repo_hygiene P2-only medium tier must exit 0 (got $rc)"; }
python3 - "$tmp/out/fleet-health-medium.json" <<'PY' || fail "3084 repo_hygiene assertions failed"
import json, sys
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
for h in ("rh_clean", "rh_freshlk", "rh_sidecar", "rh_held", "rh_livepid"):
    assert by[h]["repo_hygiene"]["level"] == "ok", (h, by[h]["repo_hygiene"])
assert by["rh_dirty"]["repo_hygiene"]["level"] == "P2" and "dirty" in by["rh_dirty"]["repo_hygiene"]["detail"], by["rh_dirty"]["repo_hygiene"]
assert by["rh_detach"]["repo_hygiene"]["level"] == "P2" and "detached HEAD" in by["rh_detach"]["repo_hygiene"]["detail"], by["rh_detach"]["repo_hygiene"]
assert by["rh_behind"]["repo_hygiene"]["level"] == "P2" and "behind origin/main by 2" in by["rh_behind"]["repo_hygiene"]["detail"], by["rh_behind"]["repo_hygiene"]
assert by["rh_idxlk"]["repo_hygiene"]["level"] == "P2" and "stale .git/index.lock" in by["rh_idxlk"]["repo_hygiene"]["detail"], by["rh_idxlk"]["repo_hygiene"]
assert by["rh_corrupt"]["repo_hygiene"]["level"] == "P2" and "git repo unreadable" in by["rh_corrupt"]["repo_hygiene"]["detail"], by["rh_corrupt"]["repo_hygiene"]
assert by["rh_deadpid"]["repo_hygiene"]["level"] == "P2" and "dead pid 999999" in by["rh_deadpid"]["repo_hygiene"]["detail"], by["rh_deadpid"]["repo_hygiene"]
assert by["rh_statelk"]["repo_hygiene"]["level"] == "P2" and "stale-job.lock: stale lock" in by["rh_statelk"]["repo_hygiene"]["detail"], by["rh_statelk"]["repo_hygiene"]
assert by["rh_dirlk"]["repo_hygiene"]["level"] == "P2" and "old-dir.lock: stale lock dir" in by["rh_dirlk"]["repo_hygiene"]["detail"], by["rh_dirlk"]["repo_hygiene"]
PY
# Prove git --no-optional-locks was used on every repo call, no destructive git ran, and dirty file is untouched.
grep -q -- '--no-optional-locks' "$f/rh_dirty/git.argv.log" || fail "3084: git --no-optional-locks not passed"
if grep -Eq '\b(reset|clean|stash)\b' "$f/rh_dirty/git.argv.log"; then fail "3084: destructive git command ran"; fi
grep -Fq 'uncommitted' "$f/rh_dirty/repo/file.txt" || fail "3084: dirty checkout was mutated"

# Missing git binary emits one finding even with 2 repos configured.
nogit_bin="$tmp/nogit-bin"
mkdir -p "$nogit_bin"
real_py=$(python3 -c 'import sys; print(sys.executable)')
printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$real_py" > "$nogit_bin/python3"
chmod +x "$nogit_bin/python3"
for cmd in bash perl awk sed grep uname ps getconf vm_stat df uptime hostname tr id cat sort; do
  p=$(command -v "$cmd" 2>/dev/null || true)
  [ -n "$p" ] && ln -sf "$p" "$nogit_bin/$cmd"
done
for cmd in node bun orca agy; do ln -sf "$tmp/bin/$cmd" "$nogit_bin/$cmd"; done
cat > "$tmp/ssh-nogit" <<EOF
#!/usr/bin/env bash
remote=\${*: -1}
set -- "\${@:1:\$#-1}"
export HOME="$FAKE_HOSTS/\${*: -1}"
FLEET_HEALTH_PATH="$nogit_bin" bash -c "\$remote"
EOF
chmod +x "$tmp/ssh-nogit"
FLEET_HEALTH_SSH="$tmp/ssh-nogit" FLEET_HEALTH_CONFIG="$tmp/rh-config.json" \
  FLEET_HEALTH_HOSTS=rh_nogit FLEET_HEALTH_NOW="$rh_now" \
  run --tier medium --state "$tmp/rh3084-nogit-state.json"
python3 - "$tmp/out/fleet-health-medium.json" <<'PY' || fail "3084 missing git binary check failed"
import json, sys
r = json.load(open(sys.argv[1]))
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "P2", chk
assert chk["detail"].count("git is not installed") == 1, chk
PY

# --- Issue #3084: claude_auth flags unread secondary managed Claude accounts as P2 without leaking emails/IDs.
for ch in cunread cunread_empty cunread_kc; do healthy "$ch"; done
printf '{"provider":"claude","verdict":"allowed","weekly_used":35.0,"ceiling":99.0,"headroom":64.0,"accounts":2,"unread":["secacct1234567890","%s"],"source":"ssh:cunread (keychain)","carried":false}\n' "$email" > "$f/cunread/usage-gate.json"
printf '{"provider":"claude","verdict":"allowed","weekly_used":35.0,"ceiling":99.0,"headroom":64.0,"accounts":2,"unread":[],"source":"ssh:cunread_empty (keychain)","carried":false}\n' > "$f/cunread_empty/usage-gate.json"
printf '{"loggedIn":false,"authMethod":"claude.ai"}\n' > "$f/cunread_kc/claude.out"
echo 1 > "$f/cunread_kc/claude.rc"
printf '{"provider":"claude","verdict":"allowed","weekly_used":35.0,"ceiling":99.0,"headroom":64.0,"accounts":2,"unread":["acct987654321"],"source":"ssh:cunread_kc (keychain)","carried":false}\n' > "$f/cunread_kc/usage-gate.json"
FLEET_HEALTH_HOSTS="cunread cunread_empty cunread_kc" run
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3084 unread claude accounts P2-only run exits $rc"; }
python3 - "$tmp/out/fleet-health-daily.json" <<'PY' || fail "3084 unread claude accounts assertions failed"
import json, sys
r = json.load(open(sys.argv[1]))
by = {h["host"]: h for h in r["hosts"]}
c1 = {c["name"]: c for c in by["cunread"]["checks"]}["claude_auth"]
assert c1["level"] == "P2", c1
assert "2 unread secondary accounts" in c1["detail"], c1
assert by["cunread"]["facts"]["claude_auth"]["unread_accounts"] == ["secacct1", "[redacted]"], by["cunread"]["facts"]["claude_auth"]
c2 = {c["name"]: c for c in by["cunread_empty"]["checks"]}["claude_auth"]
assert c2["level"] == "ok", c2
c3 = {c["name"]: c for c in by["cunread_kc"]["checks"]}["claude_auth"]
assert c3["level"] == "P2" and "1 unread secondary account (acct9876)" in c3["detail"], c3
PY
no_leak 3084-unread-claude

# --- Per-host disk thresholds (#3128): optional host_disk_thresholds overrides in root and PG disk checks.
for dh in disk_ok disk_p1 disk_p0 disk_def disk_bad_zero disk_bad_neg disk_bad_str disk_cp0_p1 disk_cp0_p0 disk_p1_below_p0; do
  healthy "$dh"
done
echo $((86 * 1048576)) > "$f/disk_ok/disk_kb"
echo $((55 * 1048576)) > "$f/disk_p1/disk_kb"
echo $((45 * 1048576)) > "$f/disk_p0/disk_kb"
echo $((86 * 1048576)) > "$f/disk_def/disk_kb"
echo $((86 * 1048576)) > "$f/disk_bad_zero/disk_kb"
echo $((86 * 1048576)) > "$f/disk_bad_neg/disk_kb"
echo $((86 * 1048576)) > "$f/disk_bad_str/disk_kb"
echo $((45 * 1048576)) > "$f/disk_cp0_p1/disk_kb"
echo $((35 * 1048576)) > "$f/disk_cp0_p0/disk_kb"
echo $((45 * 1048576)) > "$f/disk_p1_below_p0/disk_kb"
write_pg_telemetry disk_ok true 20 86 true
write_pg_telemetry disk_p1 true 20 55 true
write_pg_telemetry disk_p0 true 20 45 true
write_pg_telemetry disk_def true 20 86 true
write_pg_telemetry disk_bad_zero true 20 86 true
write_pg_telemetry disk_bad_neg true 20 86 true
write_pg_telemetry disk_bad_str true 20 86 true
write_pg_telemetry disk_cp0_p1 true 20 45 true
write_pg_telemetry disk_cp0_p0 true 20 35 true
write_pg_telemetry disk_p1_below_p0 true 20 45 true
cat > "$tmp/disk-config.json" <<'JSON'
{
  "hosts": [],
  "repos": [],
  "host_disk_thresholds": {
    "DISK_OK": {"disk_p1_gb": 60},
    "disk_p1": {"disk_p1_gb": 60},
    "disk_p0": {"disk_p1_gb": 60},
    "disk_bad_zero": {"disk_p1_gb": 0, "disk_p0_gb": 0},
    "disk_bad_neg": {"disk_p1_gb": -10, "disk_p0_gb": -5},
    "disk_bad_str": {"disk_p1_gb": "sixty", "disk_p0_gb": true},
    "disk_cp0_p1": {"disk_p1_gb": 60, "disk_p0_gb": 40},
    "disk_cp0_p0": {"disk_p1_gb": 60, "disk_p0_gb": 40},
    "disk_p1_below_p0": {"disk_p1_gb": 40}
  }
}
JSON
FLEET_HEALTH_CONFIG="$tmp/disk-config.json" \
  FLEET_HEALTH_HOSTS="disk_ok disk_p1 disk_p0 disk_def disk_bad_zero disk_bad_neg disk_bad_str disk_cp0_p1 disk_cp0_p0 disk_p1_below_p0" \
  FLEET_HEALTH_NOW="$now_ep" run --tier fast --state "$tmp/disk3128-state.json"
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "disk threshold fast tier exits $rc"; }
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "per-host disk threshold fast tier mismatch"
import json, sys
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
assert by["disk_ok"]["disk"]["level"] == "ok", by["disk_ok"]["disk"]
assert by["disk_ok"]["postgres"]["level"] == "ok", by["disk_ok"]["postgres"]
assert by["disk_p1"]["disk"]["level"] == "P1" and "under 60 GB" in by["disk_p1"]["disk"]["detail"], by["disk_p1"]["disk"]
assert by["disk_p1"]["postgres"]["level"] == "P1" and "under 60 GB" in by["disk_p1"]["postgres"]["detail"], by["disk_p1"]["postgres"]
assert by["disk_p0"]["disk"]["level"] == "P0" and "under 50 GB" in by["disk_p0"]["disk"]["detail"], by["disk_p0"]["disk"]
assert by["disk_p0"]["postgres"]["level"] == "P0" and "under 50 GB" in by["disk_p0"]["postgres"]["detail"], by["disk_p0"]["postgres"]
for h in ("disk_def", "disk_bad_zero", "disk_bad_neg", "disk_bad_str"):
    assert by[h]["disk"]["level"] == "P1" and "under 100 GB" in by[h]["disk"]["detail"], (h, by[h]["disk"])
    assert by[h]["postgres"]["level"] == "P1" and "under 100 GB" in by[h]["postgres"]["detail"], (h, by[h]["postgres"])
assert by["disk_cp0_p1"]["disk"]["level"] == "P1" and "under 60 GB" in by["disk_cp0_p1"]["disk"]["detail"], by["disk_cp0_p1"]["disk"]
assert by["disk_cp0_p1"]["postgres"]["level"] == "P1" and "under 60 GB" in by["disk_cp0_p1"]["postgres"]["detail"], by["disk_cp0_p1"]["postgres"]
assert by["disk_cp0_p0"]["disk"]["level"] == "P0" and "under 40 GB" in by["disk_cp0_p0"]["disk"]["detail"], by["disk_cp0_p0"]["disk"]
assert by["disk_cp0_p0"]["postgres"]["level"] == "P0" and "under 40 GB" in by["disk_cp0_p0"]["postgres"]["detail"], by["disk_cp0_p0"]["postgres"]
assert by["disk_p1_below_p0"]["disk"]["level"] == "P0" and "under 50 GB" in by["disk_p1_below_p0"]["disk"]["detail"], by["disk_p1_below_p0"]["disk"]
assert by["disk_p1_below_p0"]["postgres"]["level"] == "P0" and "under 50 GB" in by["disk_p1_below_p0"]["postgres"]["detail"], by["disk_p1_below_p0"]["postgres"]
PY

# Deep tier applies the same per-host disk overrides for both root disk and PG data disk.
FLEET_HEALTH_CONFIG="$tmp/disk-config.json" \
  FLEET_HEALTH_HOSTS="disk_ok disk_p1 disk_p0 disk_def" \
  FLEET_HEALTH_NOW="$now_ep" run --state "$tmp/disk3128-deep-state.json"
[ "$rc" = 1 ] || fail "disk threshold deep tier exits $rc"
python3 - "$tmp/out/fleet-health-daily.json" <<'PY' || fail "per-host disk threshold deep tier mismatch"
import json, sys
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
assert by["disk_ok"]["disk"]["level"] == "ok", by["disk_ok"]["disk"]
assert by["disk_ok"]["postgres"]["level"] == "ok", by["disk_ok"]["postgres"]
assert by["disk_p1"]["disk"]["level"] == "P1" and "under 60 GB" in by["disk_p1"]["disk"]["detail"], by["disk_p1"]["disk"]
assert by["disk_p1"]["postgres"]["level"] == "P1" and "under 60 GB" in by["disk_p1"]["postgres"]["detail"], by["disk_p1"]["postgres"]
assert by["disk_p0"]["disk"]["level"] == "P0" and "under 50 GB" in by["disk_p0"]["disk"]["detail"], by["disk_p0"]["disk"]
assert by["disk_p0"]["postgres"]["level"] == "P0" and "under 50 GB" in by["disk_p0"]["postgres"]["detail"], by["disk_p0"]["postgres"]
assert by["disk_def"]["disk"]["level"] == "P1" and "under 100 GB" in by["disk_def"]["disk"]["detail"], by["disk_def"]["disk"]
assert by["disk_def"]["postgres"]["level"] == "P1" and "under 100 GB" in by["disk_def"]["postgres"]["detail"], by["disk_def"]["postgres"]
PY

# Invalid disk_p0_gb falls back to 50 GB P0 when free space is under 50 GB.
echo $((45 * 1048576)) > "$f/disk_bad_zero/disk_kb"
write_pg_telemetry disk_bad_zero true 20 45 true
FLEET_HEALTH_CONFIG="$tmp/disk-config.json" \
  FLEET_HEALTH_HOSTS="disk_bad_zero" \
  FLEET_HEALTH_NOW="$now_ep" run --tier fast --state "$tmp/disk3128-p0fb-state.json"
[ "$rc" = 1 ] || fail "invalid disk_p0_gb fallback exits $rc"
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "invalid disk_p0_gb did not fall back to 50 GB"
import json, sys
r = json.load(open(sys.argv[1]))
by = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert by["disk"]["level"] == "P0" and "under 50 GB" in by["disk"]["detail"], by["disk"]
assert by["postgres"]["level"] == "P0" and "under 50 GB" in by["postgres"]["detail"], by["postgres"]
PY

# Unset FLEET_HEALTH_CONFIG reads host_disk_thresholds from AGENT_STATE_DIR/fleet-config.json alongside fleet-pull.json.
disk_state_dir="$tmp/disk-agent-state"
mkdir -p "$disk_state_dir"
echo '{"hosts":["miniu"],"repos":[]}' > "$disk_state_dir/fleet-pull.json"
echo '{"host_disk_thresholds":{"miniu":{"disk_p1_gb":60}}}' > "$disk_state_dir/fleet-config.json"
healthy miniu
echo $((86 * 1048576)) > "$f/miniu/disk_kb"
rc=0
env -u FLEET_HEALTH_CONFIG -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$disk_state_dir" \
  FLEET_HEALTH_HOSTS="miniu" FLEET_HEALTH_NOW="$now_ep" \
  bash "$root/script/fleet-health-check.sh" --out-dir "$tmp/out" --tier fast --state "$tmp/disk3128-fc-state.json" > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "miniu 86 GB with fleet-config.json override exits $rc"; }
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "miniu fleet-config.json override did not apply"
import json, sys
r = json.load(open(sys.argv[1]))
by = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert by["disk"]["level"] == "ok", by["disk"]
PY

# Unreadable/malformed supplemental fleet-config.json warns and falls back safely to 100 GB P1.
echo '{not-json' > "$disk_state_dir/fleet-config.json"
rc=0
env -u FLEET_HEALTH_CONFIG -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$disk_state_dir" \
  FLEET_HEALTH_HOSTS="miniu" FLEET_HEALTH_NOW="$now_ep" \
  bash "$root/script/fleet-health-check.sh" --out-dir "$tmp/out" --tier fast --state "$tmp/disk3128-fcb-state.json" > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
[ "$rc" = 1 ] || fail "malformed fleet-config.json fallback exits $rc"
grep -Fq "ignoring unreadable" "$tmp/stderr" || { cat "$tmp/stderr" >&2; fail "missing warning for malformed fleet-config.json"; }
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "malformed fleet-config.json did not fall back to 100 GB"
import json, sys
r = json.load(open(sys.argv[1]))
by = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert by["disk"]["level"] == "P1" and "under 100 GB" in by["disk"]["detail"], by["disk"]
PY

# --- Issue #3225: paused Antigravity sub-pools (paused_handled) and com.dotfiles.fleet-health-* exit 1 LaunchAgents.
p3225_now=1766800000
p3225_iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1])-60, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$p3225_now")
p3225_fut=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1])+86400, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$p3225_now")
p3225_past=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1])-3600, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$p3225_now")

write_p3225_tel() { # <host> <signed_in> <pools_json>
  local dir="$FAKE_HOSTS/$1/.local/state/agent-team"
  mkdir -p "$dir"
  python3 - "$dir/host-telemetry.json" "$p3225_now" "$p3225_iso" "$2" "$3" <<'PY'
import json, sys
path, now_s, iso, signed, pools_json = sys.argv[1:]
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": int(float(now_s) - 60),
    "agy": {"installed": True, "signed_in": signed == "true", "pools": json.loads(pools_json), "usage_ok": True},
    "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai", "expires_at": None},
    "orca": {"alive": True, "version": "1.0.0", "checked_at": iso},
}, open(path, "w"))
PY
}

# 1a. Positive path via ai_quota paused_handled + host-telemetry: claude wk=0% paused, gemini healthy -> ok.
healthy agypause_aiq
cp "$root/script/support-bot-health.sh" "$f/agypause_aiq/dotfiles/script/"
cp -R "$root/script/lib" "$f/agypause_aiq/dotfiles/script/"
write_p3225_tel agypause_aiq true '{"gemini":{"weekly_remaining_pct":84,"five_hour_remaining_pct":62},"claude":{"weekly_remaining_pct":0}}'
cat > "$tmp/p3225-usage-gate" <<EOF
#!/usr/bin/env bash
cat <<'JSON'
[
  {"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"accounts":1},
  {"provider":"antigravity/claude","verdict":"blocked","paused":true,"reason":"paused until $p3225_fut"},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":16.0,"ceiling":95.0,"headroom":79.0}
]
JSON
EOF
chmod +x "$tmp/p3225-usage-gate"
SUPPORT_BOT_HEALTH_USAGE_GATE="$tmp/p3225-usage-gate" USAGE_GATE_FLEET_PAUSES="" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS=agypause_aiq FLEET_HEALTH_NOW="$p3225_now" run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3225 agypause_aiq exits $rc"; }
[ -z "$(alerts)" ] || fail "3225 agypause_aiq has alerts: $(alerts)"
said "| ai_quota | ok |"
said "| agy_auth | ok | signed in via host-telemetry, claude wk=0%, gemini wk=84%, gemini 5h=62%, paused_handled: claude wk |"
if grep -Eq ' --? |–|—' "$tmp/out/fleet-health-daily.md"; then fail "3225 agypause_aiq used dash as punctuation"; fi

# 1b. Positive path via usage-gate-pauses.json fleet pause: telemetry host + direct CLI host + fast tier.
p3225_fleet="$tmp/p3225-fleet-pauses.json"
printf '{"schema":1,"pauses":[{"provider":"antigravity/claude","until":"%s","reason":"claude pool exhausted"}]}\n' "$p3225_fut" > "$p3225_fleet"
for h in agypause_tel agypause_cli agypause_out agypause_other_dep agypause_only; do healthy "$h"; done
write_p3225_tel agypause_tel true '{"gemini":{"weekly_remaining_pct":80,"five_hour_remaining_pct":65},"claude":{"weekly_remaining_pct":0}}'
printf 'Gemini Models\tWeekly Limit Remaining\t80%%\t%s\nClaude and GPT models\tWeekly Limit Remaining\t0%%\t%s\n' "$p3225_fut" "$p3225_fut" > "$f/agypause_cli/agy.usage.out"
write_p3225_tel agypause_out false '{"gemini":{"weekly_remaining_pct":80},"claude":{"weekly_remaining_pct":0}}'
write_p3225_tel agypause_other_dep true '{"gemini":{"weekly_remaining_pct":0},"claude":{"weekly_remaining_pct":0}}'
write_p3225_tel agypause_only true '{"claude":{"weekly_remaining_pct":0}}'

USAGE_GATE_FLEET_PAUSES="$p3225_fleet" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agypause_tel agypause_cli" FLEET_HEALTH_NOW="$p3225_now" run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3225 fleet-paused hosts exit $rc"; }
[ -z "$(alerts)" ] || fail "3225 fleet-paused hosts have alerts: $(alerts)"
said "paused_handled: claude wk"
said "paused_handled: claude-gpt wk"

USAGE_GATE_FLEET_PAUSES="$p3225_fleet" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agypause_tel" FLEET_HEALTH_NOW="$p3225_now" run --tier fast --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3225 fast tier fleet-paused host exits $rc"; }
grep -Fq "paused_handled: claude wk" "$tmp/out/fleet-health-fast.md" || fail "3225 fast tier missing paused_handled"

# 1c. Negative paths with active fleet pause: signed out, missing binary, unpaused pool depleted, only pool depleted.
healthy agypause_miss
rm -rf "$f/agypause_miss/bin"; mkdir -p "$f/agypause_miss/bin"
for t in uname uptime getconf vm_stat df ps gh claude node bun git orca; do ln -s "$tmp/bin/$t" "$f/agypause_miss/bin/$t"; done
: > "$f/agypause_miss/isolated"
USAGE_GATE_FLEET_PAUSES="$p3225_fleet" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_SSH="$tmp/ssh-isolated" FLEET_HEALTH_HOSTS="agypause_out agypause_miss agypause_other_dep agypause_only" \
  FLEET_HEALTH_NOW="$p3225_now" run --check
[ "$rc" = 1 ] || fail "3225 negative paths exited $rc"
for h in agypause_out agypause_miss agypause_other_dep agypause_only; do
  alerts | grep -Fxq "P1 $h agy_auth" || { alerts >&2; fail "3225 $h must raise P1 agy_auth"; }
done

# 1d. Negative paths for pause validity: unpaused, unrelated pause (claude/fable), expired pause, corrupt file.
p3225_unrel="$tmp/p3225-unrelated.json"
p3225_exp="$tmp/p3225-expired.json"
p3225_bad="$tmp/p3225-corrupt.json"
printf '{"schema":1,"pauses":[{"provider":"claude/fable","until":"%s","reason":"direct claude"}]}\n' "$p3225_fut" > "$p3225_unrel"
printf '{"schema":1,"pauses":[{"provider":"antigravity/claude","until":"%s","reason":"expired"}]}\n' "$p3225_past" > "$p3225_exp"
printf '{broken-json\n' > "$p3225_bad"
for pcase in "none:" "unrelated:$p3225_unrel" "expired:$p3225_exp" "corrupt:$p3225_bad"; do
  plabel=${pcase%%:*}
  ppath=${pcase#*:}
  USAGE_GATE_FLEET_PAUSES="$ppath" USAGE_GATE_RUNTIME_PAUSES="" \
    FLEET_HEALTH_HOSTS="agypause_tel" FLEET_HEALTH_NOW="$p3225_now" run --check
  [ "$rc" = 1 ] || fail "3225 pause case $plabel exited $rc (expected 1)"
  alerts | grep -Fxq "P1 agypause_tel agy_auth" || { alerts >&2; fail "3225 pause case $plabel did not raise P1 agy_auth"; }
done
USAGE_GATE_FLEET_PAUSES="" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agypause_tel" FLEET_HEALTH_NOW="$p3225_now" run --tier fast --check
[ "$rc" = 1 ] || fail "3225 fast tier unpaused depleted pool exited $rc"
grep -Fq "agy pool claude (wk) exhausted" "$tmp/out/fleet-health-fast.md" || fail "3225 fast tier missed unpaused depleted pool"
USAGE_GATE_FLEET_PAUSES="$p3225_fleet" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agypause_out agypause_only" FLEET_HEALTH_NOW="$p3225_now" run --tier fast --check
[ "$rc" = 1 ] || fail "3225 fast tier signed-out/only-pool exited $rc"
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "3225 fast tier negative paths did not raise P1 telemetry"
import json, sys
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
assert by["agypause_out"]["telemetry"]["level"] == "P1" and "agy signed out" in by["agypause_out"]["telemetry"]["detail"], by["agypause_out"]["telemetry"]
assert by["agypause_only"]["telemetry"]["level"] == "P1" and "agy pool claude (wk) exhausted" in by["agypause_only"]["telemetry"]["detail"], by["agypause_only"]["telemetry"]
PY

# 1e. SSH probe uses ConnectTimeout >= 15s (#3225).
p3225_ssh_log="$tmp/p3225-ssh.argv"
cat > "$tmp/ssh-capture" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$p3225_ssh_log"
exec "$tmp/ssh" "\$@"
EOF
chmod +x "$tmp/ssh-capture"
: > "$p3225_ssh_log"
FLEET_HEALTH_SSH="$tmp/ssh-capture" FLEET_HEALTH_HOSTS="hosta" FLEET_HEALTH_NOW="$p3225_now" run --tier fast --check
[ "$rc" = 0 ] || fail "3225 ssh-capture fast run exited $rc"
python3 - "$p3225_ssh_log" <<'PY' || fail "3225 SSH ConnectTimeout must be >= 15"
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"ConnectTimeout=(\d+)", text)
assert m and int(m.group(1)) >= 15, text
PY

# 2a. LaunchAgents positive path: com.dotfiles.fleet-health-* exit 1 with 400+ runs is NOT a crash loop.
agent_home lafh_ok
agent_job lafh_ok - 1 com.dotfiles.fleet-health-fast $'state = not running\nruns = 450\nlast exit code = 1'
agent_job lafh_ok - 1 com.dotfiles.fleet-health-medium $'state = not running\nruns = 80\nlast exit code = 1'
agent_job lafh_ok - 1 com.dotfiles.fleet-health-deep $'state = not running\nruns = 25\nlast exit code = 1'
FLEET_HEALTH_HOSTS=lafh_ok run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3225 fleet-health exit 1 LaunchAgents exited $rc"; }
[ -z "$(alerts)" ] || fail "3225 fleet-health exit 1 LaunchAgents raised alerts: $(alerts)"
said "| launchagents | ok | OK |"
no_agent_mutate lafh_ok

# 2b. LaunchAgents negative path: non-1 fatal exits (2, 127, signal), spawn scheduled, and other LaunchAgent exit 1 -> P1.
agent_home lafh_bad
agent_job lafh_bad - 2 com.dotfiles.fleet-health-fast $'state = not running\nruns = 25\nlast exit code = 2'
agent_job lafh_bad - 127 com.dotfiles.fleet-health-medium $'state = not running\nruns = 20\nlast exit code = 127'
agent_job lafh_bad - -9 com.dotfiles.fleet-health-deep $'state = not running\nruns = 25\nlast terminating signal = Killed: 9'
agent_job lafh_bad - -15 com.dotfiles.fleet-health-sig $'state = not running\nruns = 25\nlast exit code = -15'
agent_job lafh_bad - 1 com.dotfiles.fleet-health-sched $'state = spawn scheduled\nruns = 4\nlast exit code = 1'
agent_job lafh_bad - 1 com.example.other $'state = not running\nruns = 25\nlast exit code = 1'
FLEET_HEALTH_HOSTS=lafh_bad run --check
[ "$rc" = 1 ] || fail "3225 fatal fleet-health/other LaunchAgents exited $rc"
alerts | grep -Fxq "P1 lafh_bad launchagents" || { alerts >&2; fail "3225 fatal LaunchAgents not P1"; }
for text in \
  "com.dotfiles.fleet-health-fast: crash loop, exit 2 after 25 runs" \
  "com.dotfiles.fleet-health-medium: crash loop, exit 127 after 20 runs" \
  "com.dotfiles.fleet-health-deep: crash loop, signal Killed: 9 after 25 runs" \
  "com.dotfiles.fleet-health-sig: crash loop, signal 15 after 25 runs" \
  "com.dotfiles.fleet-health-sched: crash loop, state spawn scheduled" \
  "com.example.other: crash loop, exit 1 after 25 runs"; do
  said "$text"
done
if grep -Eq ' --? |–|—' "$tmp/out/fleet-health-daily.md"; then fail "3225 lafh_bad used dash as punctuation"; fi
no_agent_mutate lafh_bad

# 2c. LaunchAgents negative path P2: single non-1 fatal exit or signal on fleet-health LaunchAgent -> P2.
agent_home lafh_p2
agent_job lafh_p2 - 2 com.dotfiles.fleet-health-medium $'state = not running\nruns = 1\nlast exit code = 2'
agent_job lafh_p2 - -15 com.dotfiles.fleet-health-deep $'state = not running\nruns = 1\nlast terminating signal = Terminated: 15'
FLEET_HEALTH_HOSTS=lafh_p2 run
[ "$rc" = 0 ] || fail "3225 single non-1 fleet-health LaunchAgent P2 exited $rc"
alerts | grep -Fxq "P2 lafh_p2 launchagents" || { alerts >&2; fail "3225 single non-1 fleet-health LaunchAgent not P2"; }
said "com.dotfiles.fleet-health-medium: exit 2"
said "com.dotfiles.fleet-health-deep: signal Terminated: 15"
no_agent_mutate lafh_p2

# --- Issue #3454 (telemetry slice of #3449): publish_agy_quota preserves account identity and warns P2 when a host is missing saved accounts.
p3449_state="$tmp/p3449-ug-state"
mkdir -p "$p3449_state"
healthy agyid_a
healthy agyid_b
healthy agyid_unknown
healthy agyid_tok
write_p3449_tel() { # <host> <email_json> <subject_json> <key_json> <saved_json_or_omit>
  local dir="$FAKE_HOSTS/$1/.local/state/agent-team"
  mkdir -p "$dir"
  python3 - "$dir/host-telemetry.json" "$p3225_now" "$p3225_iso" "$p3225_fut" "$2" "$3" "$4" "$5" <<'PY'
import json, sys
path, now_s, iso, fut, em_json, sub_json, key_json, saved_json = sys.argv[1:]
agy = {
    "installed": True,
    "signed_in": True,
    "account_email": json.loads(em_json),
    "account_subject": json.loads(sub_json),
    "account_key": json.loads(key_json),
    "pools": {"gemini-pro": {"weekly_remaining_pct": 85, "weekly_resets_at": fut}},
    "usage_ok": True,
}
if saved_json != "OMIT":
    agy["saved_account_keys"] = json.loads(saved_json)
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": int(float(now_s) - 30),
    "agy": agy,
    "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai", "expires_at": None},
    "orca": {"alive": True, "version": "1.0.0", "checked_at": iso},
}, open(path, "w"))
PY
}
write_p3449_tel agyid_a '"acct-a@example.test"' '"sub-acct-a"' '"sub-acct-a"' '["sub-acct-a","acct-b@example.test"]'
write_p3449_tel agyid_b '"acct-b@example.test"' 'null' '"acct-b@example.test"' '["acct-b@example.test"]'
write_p3449_tel agyid_unknown 'null' 'null' 'null' 'OMIT'

USAGE_GATE_STATE="$p3449_state" USAGE_GATE_FLEET_PAUSES="" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agyid_a agyid_b agyid_unknown" FLEET_HEALTH_NOW="$p3225_now" run
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3454 agy identity check exited $rc (P2 must stay exit 0)"; }
python3 - "$p3449_state" "$tmp/out/fleet-health-daily.json" <<'PY' || fail "3454 quota identity or missing-account P2 mismatch"
import hashlib, json, os, sys
st, rep_path = sys.argv[1:3]
qa = json.load(open(os.path.join(st, "hosts", "agyid_a", "antigravity-quota.json")))
qb = json.load(open(os.path.join(st, "hosts", "agyid_b", "antigravity-quota.json")))
qu = json.load(open(os.path.join(st, "hosts", "agyid_unknown", "antigravity-quota.json")))
assert qa["agy"]["account_email"] == "acct-a@example.test", qa
assert qa["agy"]["account_subject"] == "sub-acct-a", qa
assert qa["agy"]["account_key"] == "sub-acct-a", qa
assert qb["agy"]["account_email"] == "acct-b@example.test", qb
assert qb["agy"]["account_subject"] is None, qb
assert qb["agy"]["account_key"] == "acct-b@example.test", qb
assert "account_key" not in qu["agy"], qu

rep = json.load(open(rep_path))
agy_alerts = [a for a in rep["alerts"] if a["check"] == "agy_accounts"]
assert len(agy_alerts) == 1, agy_alerts
assert agy_alerts[0]["level"] == "P2" and agy_alerts[0]["host"] == "agyid_b", agy_alerts[0]
expected_hash = "acct:" + hashlib.sha256(b"sub-acct-a").hexdigest()[:8]
assert expected_hash in agy_alerts[0]["detail"], agy_alerts[0]
by_host = {h["host"]: h for h in rep["hosts"]}
assert by_host["agyid_b"]["facts"]["agy_accounts"] == {"saved": 1, "fleet_total": 2, "missing": 1}
assert by_host["agyid_a"]["facts"]["agy_accounts"] == {"saved": 2, "fleet_total": 2, "missing": 0}
assert "agy_accounts" not in by_host["agyid_unknown"]["facts"], by_host["agyid_unknown"]["facts"]
PY
if grep -rqE "acct-a@example\.test|acct-b@example\.test" "$tmp/stdout" "$tmp/stderr" "$tmp/out"; then
  fail "3454 raw Antigravity email leaked into fleet-health output or reports"
fi
if grep -Eq ' --? |–|—' "$tmp/out/fleet-health-daily.md"; then fail "3454 used dash as punctuation"; fi

# Negative path: token-like values in host-telemetry.json are never published to antigravity-quota.json or reports.
write_p3449_tel agyid_tok "\"ghp_${secret}@example.test\"" "\"ya29.${secret}\"" "\"eyJ${secret}\"" "[\"ya29.${secret}\",\"1//${secret}\"]"
USAGE_GATE_STATE="$p3449_state" USAGE_GATE_FLEET_PAUSES="" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agyid_tok" FLEET_HEALTH_NOW="$p3225_now" run
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3454 token-sanitization check exited $rc"; }
if grep -rqE "${secret}|ya29\.|ghp_|eyJ|1//" "$p3449_state/hosts/agyid_tok/antigravity-quota.json" "$tmp/stdout" "$tmp/stderr" "$tmp/out"; then
  fail "3454 token-like value leaked into antigravity-quota.json or fleet-health output"
fi
python3 - "$p3449_state/hosts/agyid_tok/antigravity-quota.json" <<'PY' || fail "3454 token fields were not stripped from quota file"
import json, sys
q = json.load(open(sys.argv[1]))
assert "account_email" not in q["agy"] and "account_subject" not in q["agy"] and "account_key" not in q["agy"], q
PY

# Account-scoped Antigravity pause marks paused_handled ONLY for matching account_key, never for another or unknown account.
# Untagged pause still counts for every host (with or without account_key).
p3449_acct_pause="$tmp/p3449-acct-pause.json"
p3449_untagged_pause="$tmp/p3449-untagged-pause.json"
printf '{"schema":1,"pauses":[{"provider":"antigravity/claude","account_key":"sub-acct-a","until":"%s","reason":"acct-a claude pool exhausted"}]}\n' "$p3225_fut" > "$p3449_acct_pause"
printf '{"schema":1,"pauses":[{"provider":"antigravity/claude","until":"%s","reason":"all claude pools exhausted"}]}\n' "$p3225_fut" > "$p3449_untagged_pause"
healthy agypause_acct_a
healthy agypause_acct_b
healthy agypause_acct_none
for h_spec in "agypause_acct_a:sub-acct-a" "agypause_acct_b:sub-acct-b" "agypause_acct_none:"; do
  h_name=${h_spec%%:*}
  h_sub=${h_spec#*:}
  mkdir -p "$FAKE_HOSTS/$h_name/.local/state/agent-team"
  python3 - "$FAKE_HOSTS/$h_name/.local/state/agent-team/host-telemetry.json" "$p3225_now" "$p3225_iso" "$p3225_fut" "$h_sub" <<'PY'
import json, sys
path, now_s, iso, fut, sub = sys.argv[1:]
agy = {
    "installed": True,
    "signed_in": True,
    "account_subject": sub or None,
    "account_key": sub or None,
    "pools": {
        "gemini": {"weekly_remaining_pct": 80, "weekly_resets_at": fut},
        "claude": {"weekly_remaining_pct": 0, "weekly_resets_at": fut},
    },
    "usage_ok": True,
}
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": int(float(now_s) - 30),
    "agy": agy,
    "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai", "expires_at": None},
    "orca": {"alive": True, "version": "1.0.0", "checked_at": iso},
}, open(path, "w"))
PY
done
USAGE_GATE_FLEET_PAUSES="$p3449_acct_pause" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agypause_acct_a agypause_acct_b agypause_acct_none" FLEET_HEALTH_NOW="$p3225_now" run --check
[ "$rc" = 1 ] || fail "3454 mismatched or unknown account pause should still alert P1 (got $rc)"
alerts | grep -Fxq "P1 agypause_acct_b agy_auth" || { alerts >&2; fail "3454 agypause_acct_b must raise P1 agy_auth"; }
alerts | grep -Fxq "P1 agypause_acct_none agy_auth" || { alerts >&2; fail "3454 agypause_acct_none must raise P1 agy_auth for tagged pause"; }
if alerts | grep -Fq "agypause_acct_a agy_auth"; then fail "3454 matching account pause should suppress agypause_acct_a P1"; fi
said "paused_handled: claude wk"

USAGE_GATE_FLEET_PAUSES="$p3449_untagged_pause" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agypause_acct_a agypause_acct_b agypause_acct_none" FLEET_HEALTH_NOW="$p3225_now" run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3454 untagged pause should suppress all hosts (got $rc)"; }
[ -z "$(alerts)" ] || fail "3454 untagged pause left alerts: $(alerts)"
said "paused_handled: claude wk"

# --- Issue #3554: agy_probe stays visible across fast and deep runs after restored=false even when all readings are fresh.
p3554_ug_state="$tmp/p3554-ug-state"
p3554_fh_state="$tmp/p3554-fh-state.json"
p3554_deep_state="$tmp/p3554-deep-state.json"
p3554_log="$tmp/p3554-probe.log"
p3554_reply="$tmp/p3554-reply.json"
p3554_rc="$tmp/p3554-reply.rc"
p3554_seed="$tmp/p3554-seed-fresh"
mkdir -p "$p3554_ug_state"
healthy agyprobe_h
mkdir -p "$f/agyprobe_h/.local/state/agent-team"
python3 - "$f/agyprobe_h/.local/state/agent-team/host-telemetry.json" "$p3225_now" "$p3225_iso" "$p3225_fut" <<'PY'
import json, sys
path, now_s, iso, fut = sys.argv[1:]
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": int(float(now_s) - 30),
    "agy": {
        "installed": True,
        "signed_in": True,
        "account_subject": "sub-3554-a",
        "account_key": "sub-3554-a",
        "saved_account_keys": ["sub-3554-a", "sub-3554-b"],
        "pools": {"gemini-pro": {"weekly_remaining_pct": 85, "weekly_resets_at": fut}},
        "usage_ok": True,
    },
    "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai", "expires_at": None},
    "orca": {"alive": True, "version": "1.0.0", "checked_at": iso},
}, open(path, "w"))
PY
cat > "$tmp/p3554-usage-gate" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = show ]; then
  printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"org_uuid":"org-test","source":"ssh:agyprobe_h","carried":false}\n'
  exit 0
fi
if [ "\${1:-}" = probe-agy ]; then
  printf '%s\n' "\$*" >> "$p3554_log"
  if [ -f "$p3554_seed" ]; then
    python3 -c 'import json,sys; json.dump({"sub-3554-b":{"gemini-pro":{"pct":20.0,"resets_at":float(sys.argv[2])+86400,"observed_at":float(sys.argv[2])-30}}}, open(sys.argv[1],"w"))' \
      "$p3554_ug_state/antigravity-accounts.last-good.json" "$p3225_now"
    rm -f "$p3554_seed"
  fi
  cat "$p3554_reply"
  exit "\$(cat "$p3554_rc")"
fi
exit 0
EOF
chmod +x "$tmp/p3554-usage-gate"
p3554_run() {
  USAGE_GATE_STATE="$p3554_ug_state" USAGE_GATE_FLEET_PAUSES="" USAGE_GATE_RUNTIME_PAUSES="" \
    FLEET_HEALTH_USAGE_GATE="$tmp/p3554-usage-gate" \
    FLEET_HEALTH_HOSTS="agyprobe_h" FLEET_HEALTH_NOW="$p3225_now" run "$@"
}

# Run 1 (fast): secondary account is read (becoming fresh) while restore fails -> P2 agy_probe appears.
: > "$p3554_log"
: > "$p3554_seed"
printf '{"host":"agyprobe_h","probed":[{"account_key":"sub-3554-b","status":"ok"},{"account_key":"sub-3554-a","status":"restore_failed"}],"skipped":null,"restored":false}\n' > "$p3554_reply"
echo 1 > "$p3554_rc"
p3554_run --tier fast --state "$p3554_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3554 run 1 fast exited $rc"; }
[ "$(wc -l < "$p3554_log" | tr -d ' ')" = 1 ] || fail "3554 run 1 expected 1 probe call"
grep -Fq '"name": "agy_probe"' "$tmp/out/fleet-health-fast.json" || fail "3554 run 1 missing agy_probe row"

# Run 2 (fast): every account reading is now fresh, yet restored=false still keeps P2 agy_probe visible.
: > "$p3554_log"
printf '{"host":"agyprobe_h","probed":[],"skipped":"switch recovery pending","restored":false}\n' > "$p3554_reply"
echo 1 > "$p3554_rc"
p3554_run --tier fast --state "$p3554_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3554 run 2 fast exited $rc"; }
[ "$(wc -l < "$p3554_log" | tr -d ' ')" = 1 ] || fail "3554 run 2 did not re-probe unrestored host when readings are fresh"
grep -Fq '"name": "agy_probe"' "$tmp/out/fleet-health-fast.json" || fail "3554 run 2 dropped agy_probe row while still unrestored"

# Run 3 (deep): deep tier also re-probes and keeps P2 agy_probe visible while all readings are fresh.
: > "$p3554_log"
p3554_run --tier deep --state "$p3554_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3554 run 3 deep exited $rc"; }
[ "$(wc -l < "$p3554_log" | tr -d ' ')" = 1 ] || fail "3554 run 3 deep did not re-probe unrestored host"
grep -Fq '"name": "agy_probe"' "$tmp/out/fleet-health-daily.json" || fail "3554 run 3 deep dropped agy_probe row"

# Run 3b (fast): an SSH transport failure (skipped=ssh failed, restored=true) must NOT clear agy_probe.
: > "$p3554_log"
printf '{"host":"agyprobe_h","probed":[],"skipped":"ssh failed (TimeoutExpired)","restored":true}\n' > "$p3554_reply"
echo 0 > "$p3554_rc"
p3554_run --tier fast --state "$p3554_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3554 run 3b ssh-failed exited $rc"; }
grep -Fq '"name": "agy_probe"' "$tmp/out/fleet-health-fast.json" || fail "3554 run 3b cleared agy_probe on unverified ssh skip"

# Run 4 (fast): host answers restored=true -> agy_probe row clears.
: > "$p3554_log"
printf '{"host":"agyprobe_h","probed":[],"skipped":"all accounts fresh","restored":true}\n' > "$p3554_reply"
echo 0 > "$p3554_rc"
p3554_run --tier fast --state "$p3554_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3554 run 4 recovery exited $rc"; }
[ "$(wc -l < "$p3554_log" | tr -d ' ')" = 1 ] || fail "3554 run 4 expected 1 probe call"
if grep -Fq '"name": "agy_probe"' "$tmp/out/fleet-health-fast.json"; then fail "3554 run 4 kept agy_probe after restored=true"; fi

# Run 5 (fast) & Run 6 (deep): no unrestored host and every reading fresh -> no probe runs.
: > "$p3554_log"
p3554_run --tier fast --state "$p3554_fh_state"
p3554_run --tier deep --state "$p3554_fh_state"
[ ! -s "$p3554_log" ] || { cat "$p3554_log" >&2; fail "3554 ran probe-agy when no host was unrestored and all readings were fresh"; }

# Deep-only persistence: a deep run (without --auto-heal or --alert) persists restored=false for the next deep run.
rm -f "$p3554_ug_state/antigravity-accounts.last-good.json" "$p3554_deep_state"
: > "$p3554_log"
: > "$p3554_seed"
printf '{"host":"agyprobe_h","probed":[{"account_key":"sub-3554-b","status":"ok"}],"skipped":null,"restored":false}\n' > "$p3554_reply"
echo 1 > "$p3554_rc"
p3554_run --tier deep --state "$p3554_deep_state"
grep -Fq '"name": "agy_probe"' "$tmp/out/fleet-health-daily.json" || fail "3554 deep run 1 missing agy_probe"
: > "$p3554_log"
printf '{"host":"agyprobe_h","probed":[],"skipped":"switch recovery pending","restored":false}\n' > "$p3554_reply"
p3554_run --tier deep --state "$p3554_deep_state"
[ "$(wc -l < "$p3554_log" | tr -d ' ')" = 1 ] || fail "3554 deep run 2 did not re-probe unrestored host"
grep -Fq '"name": "agy_probe"' "$tmp/out/fleet-health-daily.json" || fail "3554 deep run 2 dropped agy_probe"

# --- Issue #3567: an unverified recheck failure (SSH error or unreadable reply) keeps host A's P2
# agy_probe row without skipping stale probes on other hosts; explicit restored=false still stops them.
p3567_ug_state="$tmp/p3567-ug-state"
p3567_fh_state="$tmp/p3567-fh-state.json"
p3567_log="$tmp/p3567-probe.log"
mkdir -p "$p3567_ug_state"
python3 -c 'import json,sys; now=float(sys.argv[2]); json.dump({"sub-3567-a":{"gemini-pro":{"pct":85.0,"resets_at":now+86400,"observed_at":now-30}},"sub-3567-b":{"gemini-pro":{"pct":20.0,"resets_at":now+86400,"observed_at":now-7200}}}, open(sys.argv[1],"w"))' \
  "$p3567_ug_state/antigravity-accounts.last-good.json" "$p3225_now"
for p3567_h in agyprobe_a agyprobe_b; do
  healthy "$p3567_h"
  mkdir -p "$f/$p3567_h/.local/state/agent-team"
  python3 - "$f/$p3567_h/.local/state/agent-team/host-telemetry.json" "$p3225_now" "$p3225_iso" "$p3225_fut" <<'PY'
import json, sys
path, now_s, iso, fut = sys.argv[1:]
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": int(float(now_s) - 30),
    "agy": {
        "installed": True,
        "signed_in": True,
        "account_subject": "sub-3567-a",
        "account_key": "sub-3567-a",
        "saved_account_keys": ["sub-3567-a", "sub-3567-b"],
        "pools": {"gemini-pro": {"weekly_remaining_pct": 85, "weekly_resets_at": fut}},
        "usage_ok": True,
    },
    "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai", "expires_at": None},
    "orca": {"alive": True, "version": "1.0.0", "checked_at": iso},
}, open(path, "w"))
PY
done
cat > "$tmp/p3567-usage-gate" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = show ]; then
  printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"org_uuid":"org-test","source":"ssh:agyprobe_a","carried":false}\n'
  exit 0
fi
if [ "\${1:-}" = probe-agy ]; then
  printf '%s\n' "\$*" >> "$p3567_log"
  host=""
  shift
  while [ \$# -gt 0 ]; do
    if [ "\$1" = "--host" ] && [ \$# -ge 2 ]; then host=\$2; shift 2; else shift; fi
  done
  cat "$tmp/p3567-reply-\${host}.out"
  exit "\$(cat "$tmp/p3567-rc-\${host}")"
fi
exit 0
EOF
chmod +x "$tmp/p3567-usage-gate"
p3567_run() {
  USAGE_GATE_STATE="$p3567_ug_state" USAGE_GATE_FLEET_PAUSES="" USAGE_GATE_RUNTIME_PAUSES="" \
    FLEET_HEALTH_USAGE_GATE="$tmp/p3567-usage-gate" \
    FLEET_HEALTH_HOSTS="agyprobe_a,agyprobe_b" FLEET_HEALTH_NOW="$p3225_now" run "$@"
}
p3567_has_agy_probe() {
  python3 - "$tmp/out/fleet-health-fast.json" "$1" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
target = sys.argv[2]
for h in doc.get("hosts", []):
    if h.get("host") == target:
        ok = any(c.get("name") == "agy_probe" and c.get("level") == "P2" for c in h.get("checks", []))
        sys.exit(0 if ok else 1)
sys.exit(1)
PY
}
printf '{"host":"agyprobe_b","probed":[{"account_key":"sub-3567-b","status":"ok"}],"skipped":null,"restored":true}\n' > "$tmp/p3567-reply-agyprobe_b.out"
echo 0 > "$tmp/p3567-rc-agyprobe_b"

# Seed: host A fails to restore -> persisted as unrestored, host B is skipped.
: > "$p3567_log"
printf '{"host":"agyprobe_a","probed":[{"account_key":"sub-3567-a","status":"restore_failed"}],"skipped":null,"restored":false}\n' > "$tmp/p3567-reply-agyprobe_a.out"
echo 1 > "$tmp/p3567-rc-agyprobe_a"
p3567_run --tier fast --state "$p3567_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3567 seed run exited $rc"; }
grep -Fq -- "--host agyprobe_a" "$p3567_log" || fail "3567 seed run did not probe host A"
if grep -Fq -- "--host agyprobe_b" "$p3567_log"; then fail "3567 seed run probed host B after restored=false"; fi
p3567_has_agy_probe agyprobe_a || fail "3567 seed run missing P2 agy_probe on host A"

# Case 1: host A recheck hits SSH timeout -> host B is still probed and host A keeps its P2 row.
: > "$p3567_log"
printf '{"host":"agyprobe_a","probed":[],"skipped":"ssh failed (TimeoutExpired)","restored":true}\n' > "$tmp/p3567-reply-agyprobe_a.out"
echo 0 > "$tmp/p3567-rc-agyprobe_a"
p3567_run --tier fast --state "$p3567_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3567 ssh-timeout run exited $rc"; }
grep -Fq -- "--host agyprobe_a" "$p3567_log" || fail "3567 ssh-timeout did not recheck host A"
grep -Fq -- "--host agyprobe_b" "$p3567_log" || fail "3567 ssh-timeout skipped stale probe on host B"
p3567_has_agy_probe agyprobe_a || fail "3567 ssh-timeout dropped P2 agy_probe on host A"
if p3567_has_agy_probe agyprobe_b; then fail "3567 ssh-timeout added agy_probe to host B"; fi

# Case 2: host A recheck gives an unreadable reply -> host B is still probed and host A keeps its P2 row.
: > "$p3567_log"
printf 'not json\n' > "$tmp/p3567-reply-agyprobe_a.out"
echo 1 > "$tmp/p3567-rc-agyprobe_a"
p3567_run --tier fast --state "$p3567_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3567 unreadable-reply run exited $rc"; }
grep -Fq -- "--host agyprobe_a" "$p3567_log" || fail "3567 unreadable-reply did not recheck host A"
grep -Fq -- "--host agyprobe_b" "$p3567_log" || fail "3567 unreadable-reply skipped stale probe on host B"
p3567_has_agy_probe agyprobe_a || fail "3567 unreadable-reply dropped P2 agy_probe on host A"
if p3567_has_agy_probe agyprobe_b; then fail "3567 unreadable-reply added agy_probe to host B"; fi

# Case 3 (negative path): host A explicitly answers restored=false -> host B is NOT probed and host A keeps its P2 row.
: > "$p3567_log"
printf '{"host":"agyprobe_a","probed":[],"skipped":"switch recovery pending","restored":false}\n' > "$tmp/p3567-reply-agyprobe_a.out"
echo 1 > "$tmp/p3567-rc-agyprobe_a"
p3567_run --tier fast --state "$p3567_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3567 restored-false run exited $rc"; }
grep -Fq -- "--host agyprobe_a" "$p3567_log" || fail "3567 restored-false did not recheck host A"
if grep -Fq -- "--host agyprobe_b" "$p3567_log"; then fail "3567 restored-false should not probe host B"; fi
p3567_has_agy_probe agyprobe_a || fail "3567 restored-false dropped P2 agy_probe on host A"

# Recovery: once host A answers restored=true, its P2 agy_probe row clears.
: > "$p3567_log"
printf '{"host":"agyprobe_a","probed":[],"skipped":"all accounts fresh","restored":true}\n' > "$tmp/p3567-reply-agyprobe_a.out"
echo 0 > "$tmp/p3567-rc-agyprobe_a"
p3567_run --tier fast --state "$p3567_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3567 recovery run exited $rc"; }
grep -Fq -- "--host agyprobe_a" "$p3567_log" || fail "3567 recovery did not recheck host A"
grep -Fq -- "--host agyprobe_b" "$p3567_log" || fail "3567 recovery did not probe host B"
if p3567_has_agy_probe agyprobe_a; then fail "3567 recovery kept agy_probe on host A after restored=true"; fi

# --- Issue #3600: a first probe cut off by SSH timeout/invalid reply marks the host for recheck
# without stopping probes on other hosts; pre-SSH skips do not mark; restored=false still stops.
p3600_ug_state="$tmp/p3600-ug-state"
p3600_fh_state="$tmp/p3600-fh-state.json"
p3600_log="$tmp/p3600-probe.log"
p3600_seed_b="$tmp/p3600-seed-b"
mkdir -p "$p3600_ug_state"
p3600_reset_stale() {
  python3 -c 'import json,sys; now=float(sys.argv[2]); json.dump({"sub-3567-a":{"gemini-pro":{"pct":85.0,"resets_at":now+86400,"observed_at":now-30}},"sub-3567-b":{"gemini-pro":{"pct":20.0,"resets_at":now+86400,"observed_at":now-7200}}}, open(sys.argv[1],"w"))' \
    "$p3600_ug_state/antigravity-accounts.last-good.json" "$p3225_now"
}
cat > "$tmp/p3600-usage-gate" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = show ]; then
  printf '{"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"org_uuid":"org-test","source":"ssh:agyprobe_a","carried":false}\n'
  exit 0
fi
if [ "\${1:-}" = probe-agy ]; then
  printf '%s\n' "\$*" >> "$p3600_log"
  host=""
  shift
  while [ \$# -gt 0 ]; do
    if [ "\$1" = "--host" ] && [ \$# -ge 2 ]; then host=\$2; shift 2; else shift; fi
  done
  if [ "\$host" = "agyprobe_b" ] && [ -f "$p3600_seed_b" ]; then
    python3 -c 'import json,sys; now=float(sys.argv[2]); json.dump({"sub-3567-a":{"gemini-pro":{"pct":85.0,"resets_at":now+86400,"observed_at":now-30}},"sub-3567-b":{"gemini-pro":{"pct":20.0,"resets_at":now+86400,"observed_at":now-30}}}, open(sys.argv[1],"w"))' \
      "$p3600_ug_state/antigravity-accounts.last-good.json" "$p3225_now"
    rm -f "$p3600_seed_b"
  fi
  cat "$tmp/p3600-reply-\${host}.out"
  exit "\$(cat "$tmp/p3600-rc-\${host}")"
fi
exit 0
EOF
chmod +x "$tmp/p3600-usage-gate"
p3600_run() {
  USAGE_GATE_STATE="$p3600_ug_state" USAGE_GATE_FLEET_PAUSES="" USAGE_GATE_RUNTIME_PAUSES="" \
    FLEET_HEALTH_USAGE_GATE="$tmp/p3600-usage-gate" \
    FLEET_HEALTH_HOSTS="agyprobe_a,agyprobe_b" FLEET_HEALTH_NOW="$p3225_now" run "$@"
}
p3600_agy_probe_detail() {
  python3 - "$tmp/out/fleet-health-fast.json" "$1" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
for h in doc.get("hosts", []):
    if h.get("host") == sys.argv[2]:
        for c in h.get("checks", []):
            if c.get("name") == "agy_probe" and c.get("level") == "P2":
                print(c.get("detail", ""))
                sys.exit(0)
sys.exit(1)
PY
}
printf '{"host":"agyprobe_b","probed":[{"account_key":"sub-3567-b","status":"ok"}],"skipped":null,"restored":true}\n' > "$tmp/p3600-reply-agyprobe_b.out"
echo 0 > "$tmp/p3600-rc-agyprobe_b"

# Case 1: first probe of host A answers ssh failed (TimeoutExpired) -> host A is marked and gets P2 unverified detail,
# host B is still probed in the same run (refreshing sub-3567-b), and follow-up rechecks keep the cut-off message (never
# falsely claiming restored=false) until host A clears on restored=true.
p3600_reset_stale
rm -f "$p3600_fh_state"
: > "$p3600_log"
: > "$p3600_seed_b"
printf '{"host":"agyprobe_a","probed":[],"skipped":"ssh failed (TimeoutExpired)","restored":true}\n' > "$tmp/p3600-reply-agyprobe_a.out"
echo 0 > "$tmp/p3600-rc-agyprobe_a"
p3600_run --tier fast --state "$p3600_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3600 timeout run 1 exited $rc"; }
grep -Fq -- "--host agyprobe_a" "$p3600_log" || fail "3600 timeout run 1 did not probe host A"
grep -Fq -- "--host agyprobe_b" "$p3600_log" || fail "3600 timeout run 1 skipped host B"
p3600_d=$(p3600_agy_probe_detail agyprobe_a) || fail "3600 timeout run 1 missing P2 agy_probe on host A"
[[ "$p3600_d" == *"cut off before restore was verified"* ]] || fail "3600 timeout run 1 wrong detail: $p3600_d"
if p3567_has_agy_probe agyprobe_b; then fail "3600 timeout run 1 added agy_probe to host B"; fi

# Run 2a & 2b (all readings fresh): another ssh timeout or switch-in-progress keeps the cut-off message, not restored=false.
for p3600_recheck in "ssh failed (TimeoutExpired)" "switch in progress"; do
  : > "$p3600_log"
  printf '{"host":"agyprobe_a","probed":[],"skipped":"%s","restored":true}\n' "$p3600_recheck" > "$tmp/p3600-reply-agyprobe_a.out"
  echo 0 > "$tmp/p3600-rc-agyprobe_a"
  p3600_run --tier fast --state "$p3600_fh_state"
  [ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3600 timeout run 2 ($p3600_recheck) exited $rc"; }
  grep -Fq -- "--host agyprobe_a" "$p3600_log" || fail "3600 timeout run 2 ($p3600_recheck) did not re-probe host A when all readings are fresh"
  if grep -Fq -- "--host agyprobe_b" "$p3600_log"; then fail "3600 timeout run 2 ($p3600_recheck) probed host B when all readings are fresh"; fi
  p3600_d=$(p3600_agy_probe_detail agyprobe_a) || fail "3600 timeout run 2 ($p3600_recheck) dropped P2 agy_probe on host A"
  [[ "$p3600_d" == *"cut off before restore was verified"* ]] || fail "3600 timeout run 2 ($p3600_recheck) wrongly said unrestored: $p3600_d"
done

# Run 3 (all readings fresh): host A answers restored=true cleanly -> clears P2 row and remembered mark.
: > "$p3600_log"
printf '{"host":"agyprobe_a","probed":[],"skipped":"all accounts fresh","restored":true}\n' > "$tmp/p3600-reply-agyprobe_a.out"
echo 0 > "$tmp/p3600-rc-agyprobe_a"
p3600_run --tier fast --state "$p3600_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3600 recovery run 3 exited $rc"; }
grep -Fq -- "--host agyprobe_a" "$p3600_log" || fail "3600 recovery run 3 did not re-probe host A"
if p3567_has_agy_probe agyprobe_a; then fail "3600 recovery run 3 kept agy_probe on host A after restored=true"; fi

# Run 4 (all readings fresh): host A is cleared -> no probe runs.
: > "$p3600_log"
p3600_run --tier fast --state "$p3600_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3600 post-clear run 4 exited $rc"; }
[ ! -s "$p3600_log" ] || { cat "$p3600_log" >&2; fail "3600 post-clear run 4 still probed after recovery"; }

# Case 1b: if a cut-off host later answers restored=false, it upgrades to the unrestored message and keeps it across a later timeout.
p3600_reset_stale
rm -f "$p3600_fh_state"
: > "$p3600_log"
: > "$p3600_seed_b"
printf '{"host":"agyprobe_a","probed":[],"skipped":"ssh failed (TimeoutExpired)","restored":true}\n' > "$tmp/p3600-reply-agyprobe_a.out"
echo 0 > "$tmp/p3600-rc-agyprobe_a"
p3600_run --tier fast --state "$p3600_fh_state"
p3600_d=$(p3600_agy_probe_detail agyprobe_a) || fail "3600 upgrade run 1 missing P2"
[[ "$p3600_d" == *"cut off before restore was verified"* ]] || fail "3600 upgrade run 1 wrong detail: $p3600_d"
printf '{"host":"agyprobe_a","probed":[],"skipped":"switch recovery pending","restored":false}\n' > "$tmp/p3600-reply-agyprobe_a.out"
echo 1 > "$tmp/p3600-rc-agyprobe_a"
p3600_run --tier fast --state "$p3600_fh_state"
p3600_d=$(p3600_agy_probe_detail agyprobe_a) || fail "3600 upgrade run 2 missing P2"
[[ "$p3600_d" == *"was not restored"* ]] || fail "3600 upgrade run 2 did not upgrade to unrestored detail: $p3600_d"
printf '{"host":"agyprobe_a","probed":[],"skipped":"ssh failed (TimeoutExpired)","restored":true}\n' > "$tmp/p3600-reply-agyprobe_a.out"
echo 0 > "$tmp/p3600-rc-agyprobe_a"
p3600_run --tier fast --state "$p3600_fh_state"
p3600_d=$(p3600_agy_probe_detail agyprobe_a) || fail "3600 upgrade run 3 missing P2"
[[ "$p3600_d" == *"was not restored"* ]] || fail "3600 upgrade run 3 lost unrestored detail on later timeout: $p3600_d"

# Case 2: first probe cut off with invalid JSON, empty dict (dropped SSH stdout), or non-zero unreadable reply marks A, probes B, and clears on recovery.
for p3600_bad in "json" "empty_dict" "rc1"; do
  p3600_reset_stale
  rm -f "$p3600_fh_state"
  : > "$p3600_log"
  : > "$p3600_seed_b"
  if [ "$p3600_bad" = "json" ]; then
    printf '{"host":"agyprobe_a","probed":[],"skipped":"invalid JSON from agyprobe_a","restored":true}\n' > "$tmp/p3600-reply-agyprobe_a.out"
    echo 0 > "$tmp/p3600-rc-agyprobe_a"
  elif [ "$p3600_bad" = "empty_dict" ]; then
    printf '{}\n' > "$tmp/p3600-reply-agyprobe_a.out"
    echo 0 > "$tmp/p3600-rc-agyprobe_a"
  else
    printf 'not json\n' > "$tmp/p3600-reply-agyprobe_a.out"
    echo 1 > "$tmp/p3600-rc-agyprobe_a"
  fi
  p3600_run --tier fast --state "$p3600_fh_state"
  [ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3600 $p3600_bad run 1 exited $rc"; }
  grep -Fq -- "--host agyprobe_b" "$p3600_log" || fail "3600 $p3600_bad run 1 skipped host B"
  p3600_d=$(p3600_agy_probe_detail agyprobe_a) || fail "3600 $p3600_bad run 1 missing P2 agy_probe on host A"
  [[ "$p3600_d" == *"cut off before restore was verified"* ]] || fail "3600 $p3600_bad run 1 wrong detail: $p3600_d"
  : > "$p3600_log"
  printf '{"host":"agyprobe_a","probed":[],"skipped":"all accounts fresh","restored":true}\n' > "$tmp/p3600-reply-agyprobe_a.out"
  echo 0 > "$tmp/p3600-rc-agyprobe_a"
  p3600_run --tier fast --state "$p3600_fh_state"
  grep -Fq -- "--host agyprobe_a" "$p3600_log" || fail "3600 $p3600_bad run 2 did not re-probe host A"
  if p3567_has_agy_probe agyprobe_a; then fail "3600 $p3600_bad run 2 kept agy_probe after restored=true"; fi
done

# Case 3 (negative path): pre-SSH skips ("ssh disabled" and "invalid host name") do not mark host A.
for p3600_skip in "ssh disabled" "invalid host name: agyprobe_a"; do
  p3600_reset_stale
  rm -f "$p3600_fh_state"
  : > "$p3600_log"
  : > "$p3600_seed_b"
  printf '{"host":"agyprobe_a","probed":[],"skipped":"%s","restored":true}\n' "$p3600_skip" > "$tmp/p3600-reply-agyprobe_a.out"
  echo 0 > "$tmp/p3600-rc-agyprobe_a"
  p3600_run --tier fast --state "$p3600_fh_state"
  [ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3600 pre-ssh skip ($p3600_skip) run 1 exited $rc"; }
  grep -Fq -- "--host agyprobe_a" "$p3600_log" || fail "3600 pre-ssh skip ($p3600_skip) did not probe host A"
  grep -Fq -- "--host agyprobe_b" "$p3600_log" || fail "3600 pre-ssh skip ($p3600_skip) skipped host B"
  if p3567_has_agy_probe agyprobe_a; then fail "3600 pre-ssh skip ($p3600_skip) must not add P2 agy_probe to host A"; fi
  : > "$p3600_log"
  p3600_run --tier fast --state "$p3600_fh_state"
  [ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3600 pre-ssh skip ($p3600_skip) run 2 exited $rc"; }
  [ ! -s "$p3600_log" ] || { cat "$p3600_log" >&2; fail "3600 pre-ssh skip ($p3600_skip) wrongly remembered host A for recheck"; }
done

# Case 4 (negative path): restored=false on first probe still gives P2 unrestored row and stops the loop.
p3600_reset_stale
rm -f "$p3600_fh_state"
: > "$p3600_log"
printf '{"host":"agyprobe_a","probed":[{"account_key":"sub-3567-a","status":"restore_failed"}],"skipped":null,"restored":false}\n' > "$tmp/p3600-reply-agyprobe_a.out"
echo 1 > "$tmp/p3600-rc-agyprobe_a"
p3600_run --tier fast --state "$p3600_fh_state"
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3600 restored-false run exited $rc"; }
grep -Fq -- "--host agyprobe_a" "$p3600_log" || fail "3600 restored-false did not probe host A"
if grep -Fq -- "--host agyprobe_b" "$p3600_log"; then fail "3600 restored-false should stop the loop before host B"; fi
p3600_d=$(p3600_agy_probe_detail agyprobe_a) || fail "3600 restored-false missing P2 agy_probe on host A"
[[ "$p3600_d" == *"was not restored"* ]] || fail "3600 restored-false wrong detail: $p3600_d"

# --- Issue #3577: LaunchAgent running-signal false alarm, recovery attempt counts, anchored SECRET_LIKE_RE, and two-config disk thresholds.

# 1a. Running LaunchAgent whose only failure is an old terminating signal is not a crash loop.
agent_home la3577_ok
agent_job la3577_ok 123 -15 com.x.sig $'state = running\nruns = 25\nlast terminating signal = Terminated: 15\nproperties = runatload'
agent_job la3577_ok 124 -15 com.x.negexit $'state = running\nruns = 25\nlast exit code = -15\nproperties = runatload'
agent_job la3577_ok 125 -15 com.x.statussig $'state = running\nruns = 25\nproperties = runatload'
FLEET_HEALTH_HOSTS=la3577_ok run --check
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3577 running LaunchAgent with old signal exited $rc"; }
[ -z "$(alerts)" ] || fail "3577 running LaunchAgent with old signal raised alerts: $(alerts)"
said "| launchagents | ok | OK |"
no_agent_mutate la3577_ok

# 1b. Negative path: a LaunchAgent exiting with an error again and again is still P1, including when caught running.
agent_home la3577_bad
agent_job la3577_bad 126 7 com.x.errrun $'state = running\nruns = 25\nlast exit code = 7\nlast terminating signal = Terminated: 15\nproperties = runatload'
agent_job la3577_bad - 7 com.x.errstop $'state = not running\nruns = 25\nlast exit code = 7\nproperties = runatload'
agent_job la3577_bad - -15 com.x.sigstop $'state = not running\nruns = 25\nlast terminating signal = Terminated: 15\nproperties = runatload'
FLEET_HEALTH_HOSTS=la3577_bad run --check
[ "$rc" = 1 ] || fail "3577 repeating error LaunchAgents exited $rc"
alerts | grep -Fxq "P1 la3577_bad launchagents" || { alerts >&2; fail "3577 repeating error LaunchAgents not P1"; }
for text in \
  "com.x.errrun: crash loop, exit 7 after 25 runs" \
  "com.x.errstop: crash loop, exit 7 after 25 runs" \
  "com.x.sigstop: crash loop, signal Terminated: 15 after 25 runs"; do
  said "$text"
done
no_agent_mutate la3577_bad

# 2. Recovery attempt counts include only healed and failed rows, never deferred or escalate.
sick
p3577_heal_state="$tmp/p3577-heal-state.json"
python3 - "$p3577_heal_state" "$trend_now" <<'PY'
import json, sys
path, now = sys.argv[1], float(sys.argv[2])
json.dump({
    "schema": 1,
    "active": {},
    "heal_attempts": {},
    "history": [
        {"ts": now - 86400, "at": "2026-12-26T04:00:00+08:00", "heal_count": 1, "healed_count": 1, "hosts": {}},
    ],
}, open(path, "w"))
PY
FLEET_HEALTH_HOSTS="hacct hout hbusy" FLEET_HEALTH_NOW="$trend_now" FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" \
  run --state "$p3577_heal_state" --auto-heal
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3577 heal counts run 1 exited $rc"; }
said "2 snapshots over 1.0d. Recovery actions: 3 attempted, 2 succeeded."
python3 - "$tmp/out/fleet-health-daily.json" "$p3577_heal_state" <<'PY' || fail "3577 run 1 heal_count mismatch"
import json, sys
rep = json.load(open(sys.argv[1]))
st = json.load(open(sys.argv[2]))
statuses = sorted(h["status"] for h in rep["heals"])
assert statuses == ["deferred", "failed", "healed"], statuses
last = st["history"][-1]
assert last["heal_count"] == 2 and last["healed_count"] == 1, last
PY

FLEET_HEALTH_HOSTS="hout hbusy" FLEET_HEALTH_NOW="$((trend_now + 3600))" FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" \
  run --state "$p3577_heal_state" --auto-heal
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3577 heal counts run 2 exited $rc"; }
said "3 snapshots over 1.0d. Recovery actions: 3 attempted, 2 succeeded."
python3 - "$tmp/out/fleet-health-daily.json" "$p3577_heal_state" <<'PY' || fail "3577 run 2 heal_count mismatch"
import json, sys
rep = json.load(open(sys.argv[1]))
st = json.load(open(sys.argv[2]))
statuses = sorted(h["status"] for h in rep["heals"])
assert statuses == ["deferred", "escalate"], statuses
last = st["history"][-1]
assert last["heal_count"] == 0 and last["healed_count"] == 0, last
PY

# 3. SECRET_LIKE_RE anchors at the start: desk-team@x.test and heyjude@x.test are kept, real secret prefixes dropped.
p3577_ug_state="$tmp/p3577-ug-state"
mkdir -p "$p3577_ug_state"
for ah in agyid_desk agyid_jude agyid_prefix_bad; do healthy "$ah"; done
write_p3449_tel agyid_desk '"desk-team@x.test"' 'null' '"desk-team@x.test"' '["desk-team@x.test","heyjude@x.test"]'
write_p3449_tel agyid_jude '"heyjude@x.test"' 'null' '"heyjude@x.test"' '["desk-team@x.test","heyjude@x.test"]'
write_p3449_tel agyid_prefix_bad '"sk-real@x.test"' '"eyJreal"' '"sk-real@x.test"' '["sk-real@x.test","eyJreal","desk-team@x.test"]'
USAGE_GATE_STATE="$p3577_ug_state" USAGE_GATE_FLEET_PAUSES="" USAGE_GATE_RUNTIME_PAUSES="" \
  FLEET_HEALTH_HOSTS="agyid_desk agyid_jude agyid_prefix_bad" FLEET_HEALTH_NOW="$p3225_now" run
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3577 anchored secret regex check exited $rc"; }
python3 - "$p3577_ug_state" "$tmp/out/fleet-health-daily.json" <<'PY' || fail "3577 anchored secret regex mismatch"
import json, os, sys
st, rep_path = sys.argv[1:3]
qd = json.load(open(os.path.join(st, "hosts", "agyid_desk", "antigravity-quota.json")))
qj = json.load(open(os.path.join(st, "hosts", "agyid_jude", "antigravity-quota.json")))
qb = json.load(open(os.path.join(st, "hosts", "agyid_prefix_bad", "antigravity-quota.json")))
assert qd["agy"]["account_email"] == "desk-team@x.test" and qd["agy"]["account_key"] == "desk-team@x.test", qd
assert qj["agy"]["account_email"] == "heyjude@x.test" and qj["agy"]["account_key"] == "heyjude@x.test", qj
assert "account_email" not in qb["agy"] and "account_subject" not in qb["agy"] and "account_key" not in qb["agy"], qb
rep = json.load(open(rep_path))
by_host = {h["host"]: h for h in rep["hosts"]}
assert by_host["agyid_desk"]["facts"]["agy_accounts"] == {"saved": 2, "fleet_total": 2, "missing": 0}, by_host["agyid_desk"]
assert by_host["agyid_jude"]["facts"]["agy_accounts"] == {"saved": 2, "fleet_total": 2, "missing": 0}, by_host["agyid_jude"]
assert by_host["agyid_prefix_bad"]["facts"]["agy_accounts"] == {"saved": 1, "fleet_total": 2, "missing": 1}, by_host["agyid_prefix_bad"]
PY

# 4. Bad per-host disk threshold in second config keeps good value from first; with no good value, global default applies.
p3577_disk_state="$tmp/p3577-disk-state"
mkdir -p "$p3577_disk_state"
cat > "$p3577_disk_state/fleet-config.json" <<'JSON'
{
  "host_disk_thresholds": {
    "disk_keep": {"disk_p0_gb": 30, "disk_p1_gb": 60},
    "disk_both_bad": {"disk_p0_gb": -5, "disk_p1_gb": "bad"}
  }
}
JSON
cat > "$p3577_disk_state/fleet-pull.json" <<'JSON'
{
  "hosts": ["disk_keep", "disk_both_bad"],
  "repos": [],
  "host_disk_thresholds": {
    "disk_keep": {"disk_p0_gb": 0, "disk_p1_gb": "bad"},
    "disk_both_bad": {"disk_p0_gb": null, "disk_p1_gb": 0}
  }
}
JSON
healthy disk_keep
healthy disk_both_bad
echo $((70 * 1048576)) > "$f/disk_keep/disk_kb"
echo $((70 * 1048576)) > "$f/disk_both_bad/disk_kb"
rc=0
env -u FLEET_HEALTH_CONFIG -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$p3577_disk_state" \
  FLEET_HEALTH_HOSTS="disk_keep,disk_both_bad" FLEET_HEALTH_NOW="$now_ep" \
  bash "$root/script/fleet-health-check.sh" --out-dir "$tmp/out" --tier fast --state "$tmp/p3577-disk-70-state.json" > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
[ "$rc" = 1 ] || fail "3577 two-config disk 70 GB exited $rc"
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "3577 two-config disk 70 GB threshold mismatch"
import json, sys
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
assert by["disk_keep"]["disk"]["level"] == "ok", by["disk_keep"]["disk"]
assert by["disk_both_bad"]["disk"]["level"] == "P1" and "under 100 GB" in by["disk_both_bad"]["disk"]["detail"], by["disk_both_bad"]["disk"]
PY

echo $((40 * 1048576)) > "$f/disk_keep/disk_kb"
echo $((40 * 1048576)) > "$f/disk_both_bad/disk_kb"
rc=0
env -u FLEET_HEALTH_CONFIG -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$p3577_disk_state" \
  FLEET_HEALTH_HOSTS="disk_keep,disk_both_bad" FLEET_HEALTH_NOW="$now_ep" \
  bash "$root/script/fleet-health-check.sh" --out-dir "$tmp/out" --tier fast --state "$tmp/p3577-disk-40-state.json" > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
[ "$rc" = 1 ] || fail "3577 two-config disk 40 GB exited $rc"
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "3577 two-config disk 40 GB threshold mismatch"
import json, sys
r = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in r["hosts"]}
assert by["disk_keep"]["disk"]["level"] == "P1" and "under 60 GB" in by["disk_keep"]["disk"]["detail"], by["disk_keep"]["disk"]
assert by["disk_both_bad"]["disk"]["level"] == "P0" and "under 50 GB" in by["disk_both_bad"]["disk"]["detail"], by["disk_both_bad"]["disk"]
PY

# --- Issue #3642: fresh telemetry with claude.installed=false reports not installed (P1), not logged out.
write_p3642_tel() { # <host> <age_sec> <claude_json>
  local dir="$FAKE_HOSTS/$1/.local/state/agent-team"
  mkdir -p "$dir"
  python3 - "$dir/host-telemetry.json" "$2" "$3" <<'PY'
import json, sys, time
from datetime import datetime, timezone
path, age, claude_raw = sys.argv[1:4]
ts = int(time.time() - int(age))
iso = datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
json.dump({
    "schema": 1,
    "generated_at": iso,
    "generated_at_epoch": ts,
    "agy": {"installed": True, "signed_in": True, "pools": {}, "usage_ok": True},
    "claude": json.loads(claude_raw),
    "orca": {"alive": True, "version": "1.0.0", "checked_at": iso},
}, open(path, "w"))
PY
}
for h in c3642_miss c3642_out c3642_legacy_out c3642_null_out c3642_legacy_in c3642_stale_miss; do healthy "$h"; done
write_p3642_tel c3642_miss 60 '{"installed":false,"logged_in":false,"auth_method":null,"expires_at":null}'
write_p3642_tel c3642_out 60 '{"installed":true,"logged_in":false,"auth_method":"claude.ai","expires_at":null}'
write_p3642_tel c3642_legacy_out 60 '{"logged_in":false}'
write_p3642_tel c3642_null_out 60 '{"installed":null,"logged_in":false}'
write_p3642_tel c3642_legacy_in 60 '{"logged_in":true}'
write_p3642_tel c3642_stale_miss 1200 '{"installed":false,"logged_in":false,"auth_method":null,"expires_at":null}'

FLEET_HEALTH_HOSTS="c3642_miss c3642_out c3642_legacy_out c3642_null_out c3642_legacy_in c3642_stale_miss" run
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3642 daily telemetry suite exited $rc"; }
python3 - "$tmp/out/fleet-health-daily.json" <<'PY' || fail "3642 daily telemetry assertions failed"
import json, sys
rep = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in rep["hosts"]}
facts = {h["host"]: h["facts"] for h in rep["hosts"]}

assert by["c3642_miss"]["claude"] == {"name": "claude", "level": "P1", "detail": "claude is not installed"}, by["c3642_miss"]["claude"]
assert by["c3642_miss"]["claude_auth"] == {"name": "claude_auth", "level": "P1", "detail": "claude is not installed"}, by["c3642_miss"]["claude_auth"]
assert facts["c3642_miss"]["claude_auth"]["state"] == "missing", facts["c3642_miss"]["claude_auth"]
assert facts["c3642_miss"]["claude_auth"]["logged_in"] is False, facts["c3642_miss"]["claude_auth"]

for h in ("c3642_out", "c3642_legacy_out", "c3642_null_out"):
    assert by[h]["claude"] == {"name": "claude", "level": "P1", "detail": "logged out: host-telemetry reports claude logged_in=false"}, (h, by[h]["claude"])
    assert by[h]["claude_auth"] == {"name": "claude_auth", "level": "P1", "detail": "logged out (host-telemetry reports logged_in=false)"}, (h, by[h]["claude_auth"])

assert by["c3642_legacy_in"]["claude"]["level"] == "ok", by["c3642_legacy_in"]["claude"]
assert by["c3642_legacy_in"]["claude_auth"]["level"] == "ok", by["c3642_legacy_in"]["claude_auth"]

assert by["c3642_stale_miss"]["claude"]["level"] == "P2", by["c3642_stale_miss"]["claude"]
assert by["c3642_stale_miss"]["claude_auth"]["level"] == "P2", by["c3642_stale_miss"]["claude_auth"]
PY

FLEET_HEALTH_HOSTS="c3642_miss c3642_out c3642_legacy_out" run --tier fast
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3642 fast telemetry suite exited $rc"; }
python3 - "$tmp/out/fleet-health-fast.json" <<'PY' || fail "3642 fast telemetry assertions failed"
import json, sys
rep = json.load(open(sys.argv[1]))
by = {h["host"]: {c["name"]: c for c in h["checks"]} for h in rep["hosts"]}
assert by["c3642_miss"]["telemetry"]["level"] == "P1" and "claude is not installed" in by["c3642_miss"]["telemetry"]["detail"], by["c3642_miss"]["telemetry"]
assert "logged out" not in by["c3642_miss"]["telemetry"]["detail"], by["c3642_miss"]["telemetry"]
for h in ("c3642_out", "c3642_legacy_out"):
    assert by[h]["telemetry"]["level"] == "P1" and "claude logged out" in by[h]["telemetry"]["detail"], (h, by[h]["telemetry"])
PY

# --- Usage and config errors exit 2 and never repeat a value that may hold a password.
usage_error() { # <name>
  [ "$rc" = 2 ] || fail "$1 exits $rc, expected 2"
  no_leak "$1"
}
run --nope; usage_error "unknown flag"
run --tier bogus; usage_error "bad tier"
run --json --md; usage_error "two views"
FLEET_HEALTH_HOSTS="-oProxyCommand=x" run; usage_error "host name that is an ssh option"
FLEET_HEALTH_HOSTS=hosta FLEET_HEALTH_DB_PROBE="postgres://u:$secret@db.test:5432/x" run; usage_error "database URL"
FLEET_HEALTH_CONFIG="$tmp/none.json" run; usage_error "missing config"
echo '{"hosts":[]}' > "$tmp/config.json"
run; usage_error "no hosts"
echo "not json" > "$tmp/config.json"
run; usage_error "broken config"

echo "PASS: fleet-health-check"
