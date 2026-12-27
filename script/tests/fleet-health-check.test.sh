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
mkdir -p "$FAKE_HOSTS" "$HOME" "$tmp/bin"
secret=PLANTEDSECRET1234567890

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

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$tmp/bin/$1"; }
stub uname 'echo Darwin'
stub uptime 'echo "11:00  up 3 days, 2 users, load averages: $(cat "$HOME/load") 1.00 1.00"'
stub getconf 'echo 4'
stub vm_stat 'echo "Mach Virtual Memory Statistics: (page size of 16384 bytes)"; echo "Pages free: $(cat "$HOME/pages")."'
stub df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"; echo "/dev/x 1 1 $(cat "$HOME/disk_kb") 1% /"'
stub ps 'case "$*" in *pid=*) cat "$HOME/ps" ;; *) sed -E "s/^[0-9]+ [0-9]+ //" "$HOME/ps" ;; esac'
login='echo "Token: ghp_PLANTEDSECRET1234567890 sk-ant-PLANTEDSECRET1234567890"'
stub gh "$login"'; [ ! -f "$HOME/gh.out" ]'
stub claude "$login"'; [ ! -f "$HOME/claude.rc" ] || exit "$(cat "$HOME/claude.rc")"'
for tool in node bun git orca agy; do stub "$tool" "echo $tool v1.2.3"; done
chmod +x "$tmp/ssh" "$tmp/agents" "$tmp"/bin/*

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
    "60 1 /Applications/Chrome --type=renderer --headless" "61 50 /Applications/Chrome --headless" > "$home/ps"
  wrap_end "$1" "$two_hours" 0
  agents "$1" allowed "ssh:$1 (keychain)" false true ""
  : > "$home/stale"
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
  if grep -rq PLANTEDSECRET "$tmp/stdout" "$tmp/stderr" "$tmp/out"; then fail "$1: a secret came out"; fi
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
echo 1 > "$FAKE_HOSTS/hostc/claude.rc"
agents hostc allowed "/state/usage-gate/hosts/hostc/claude-rate-limits.json" false true ""
# hostb is a Mac whose keychain ssh cannot read, and a Linux timer host that logs no phase=end line.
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
agents claudeout allowed "same-org-peer:hosta" false true ""
echo 142 > "$f/claudehang/claude.rc" # hit the time limit: a fresh usage reading must not hide it
agents claudeexp unknown "ssh:claudeexp" false true '"claude_unknown"'
: > "$f/ghout/gh.out"
agents agyout allowed "ssh:agyout" false false '"agy_unavailable"'
printf '#!/usr/bin/env bash\necho sk-%s\nexit 1\n' "$secret" > "$f/codexout/bin/codex"
chmod +x "$f/codexout/bin/codex"
printf '%s\n' "FAIL orca-daemon: orca_daemon_mismatch app-old app-new 42. Reopen Orca" "fleet-host-check: 8 passed, 1 failed" > "$f/daemon/hostcheck"
printf '%s\n' "FAIL pmset sleep: expected 0, got 5 password=$secret https://u:$secret@x.test" "fleet-host-check: 8 passed, 1 failed" > "$f/power/hostcheck"
echo "1 0 /sbin/launchd" > "$f/runner/ps"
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
P1 claudeacct claude
P1 claudeexp claude
P1 claudehang claude
P1 claudeout claude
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
  "terminal list") echo "{\"ok\":true,\"result\":{\"terminals\":[],\"truncated\":false}}" ;;
  *) echo orca v1.2.3 ;;
esac'
stub asdf "$log"'printf "#!/bin/sh\necho v77.1.2\n" > "$HOME/bin/node"'
stub launchctl '[ "$1" != list ] || { echo "PID Status Label"; exit; }; '"$log"'cp "$HOME/ps.healed" "$HOME/ps"'
stub osascript "$log"
stub fakekill "$log"'grep -v "^$1 " "$HOME/ps" > "$HOME/ps.new"; mv "$HOME/ps.new" "$HOME/ps"'
stub open "$log"'echo "fleet-host-check: 9 passed, 0 failed" > "$HOME/hostcheck"'
stub usage-gate "$log"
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
  echo "1 0 /sbin/launchd" > "$f/hrunner/ps"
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
[ "$rc" = 1 ] || { cat "$tmp/stderr" >&2; fail "--auto-heal exits $rc with two alerts left"; }
[ "$(alerts)" = "$(printf '%s\n' "P1 hbusy orca_daemon" "P1 hout claude")" ] || { cat "$tmp/out/fleet-health-daily.md" >&2; fail "wrong alerts after --auto-heal"; }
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

# --- Tiered checks (fast, medium, deep), 2-strike SSH debounce and team-audit schema invariants (#3081).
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

# Tick 2: 2nd consecutive SSH failure fires 1 P0 push.
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$tier_state"
[ "$rc" = 1 ] || fail "fast tick 2 SSH failure should exit 1 (got $rc)"
[ "$(wc -l < "$alert_log" | tr -d ' ')" = 1 ] || { cat "$alert_log" >&2; fail "tick 2 should fire 1 P0 push"; }
grep -Fq '"level": "P0"' "$alert_log" || fail "tick 2 alert should be P0"

# Tick 3: deduped (still 1 alert).
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$tier_state"
[ "$(wc -l < "$alert_log" | tr -d ' ')" = 1 ] || fail "tick 3 should dedupe P0 push"

# Tick 4: recovered -> 1 recovery notice.
rm -f "$f/down_debounce/unreachable"
FLEET_HEALTH_HOSTS=down_debounce FLEET_HEALTH_ALERT_CMD="$alert_bin" FLEET_HEALTH_NOW="$now_ep" \
  run --tier fast --alert --state "$tier_state"
[ "$rc" = 0 ] || fail "fast recovery tick should exit 0 (got $rc)"
[ "$(wc -l < "$alert_log" | tr -d ' ')" = 2 ] || fail "recovery should emit 1 recovery notice"
grep -Fq '"event": "recovery"' "$alert_log" || fail "missing recovery event"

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
