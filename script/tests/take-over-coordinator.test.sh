#!/usr/bin/env bash
# take-over-coordinator.sh against fixture clones of a local bare origin.
# Never touches the real HOME, ~/agent-state, ~/.claude/state, real processes, real Orca or real launchd.
# HOME is a temp folder, ssh, launchctl, hostname, ps, pkill, killall and orca are fakes first on PATH.
# Uses real ~/agent-state/sync.sh when available (AGENT_STATE_SRC), or a self-contained stub with the same
# coordinator fence when running inside an isolated HOME (such as checks-local.sh or CI).
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
script="$root/script/take-over-coordinator.sh"
src=${AGENT_STATE_SRC:-$HOME/agent-state}

base=$(mktemp -d)
trap 'rm -rf "$base"' EXIT
# shellcheck source=lib/git-identity.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/git-identity.sh"
use_test_git_identity "$base"

if ! grep -q 'coordinator refused' "$src/sync.sh" 2>/dev/null; then
  src="$base/stub-agent-state"
  mkdir -p "$src/hooks"
  : >"$src/excludes.txt"
  : >"$src/.gitignore"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$src/scan.sh"
  chmod +x "$src/scan.sh"
  cat >"$src/sync.sh" <<'STUBSYNC'
#!/usr/bin/env bash
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here" || exit 2
mode=${1:-push}
expand() { printf '%s' "${1//\$HOME/$HOME}"; }
manifest_rows() { grep -v -E '^[[:space:]]*(#|$)' manifest.conf; }
case "$mode" in
  pull)
    while read -r dest live; do
      live=$(expand "$live")
      [ -e "$dest" ] || continue
      if [ -d "$dest" ]; then
        mkdir -p "$live"
        cp -R "$dest/." "$live/"
      else
        mkdir -p "$(dirname "$live")"
        cp "$dest" "$live"
      fi
    done < <(manifest_rows)
    ;;
  push)
    git fetch -q origin || exit 1
    want=$(git show origin/main:coordinator.conf 2>/dev/null | awk '$1 == "coordinator" { print tolower($2); exit }')
    me=$(hostname -s | tr '[:upper:]' '[:lower:]')
    if [ -z "$want" ] || [ "$me" != "$want" ]; then
      echo "coordinator refused: this host is not ${want:-unknown}"
      exit 1
    fi
    git merge -q --ff-only origin/main || exit 1
    while read -r dest live; do
      live=$(expand "$live")
      [ -e "$live" ] || continue
      if [ -d "$live" ]; then
        mkdir -p "$dest"
        cp -R "$live/." "$dest/"
      else
        mkdir -p "$(dirname "$dest")"
        cp "$live" "$dest"
      fi
    done < <(manifest_rows)
    git add -A
    if git diff --cached --quiet; then
      echo "no changes"
    else
      git commit -q --no-verify -m "sync $me"
      git push -q origin HEAD:main || exit 1
      echo "pushed"
    fi
    ;;
  install-agent)
    name=${2:?}
    name=${name%.plist}
    mkdir -p "$HOME/Library/LaunchAgents"
    sed "s|__HOME__|$HOME|g" "LaunchAgents/$name.plist" >"$HOME/Library/LaunchAgents/$name.plist"
    if [ "${AGENT_STATE_SKIP_LAUNCHCTL:-0}" != 1 ]; then
      launchctl bootout "gui/$(id -u)/$name" >/dev/null 2>&1 || true
      launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/$name.plist" || exit 1
    fi
    ;;
  *) exit 2 ;;
esac
STUBSYNC
  chmod +x "$src/sync.sh"
fi

pass=0 fail=0
DESC=
check() { if "$@"; then pass=$((pass + 1)); echo "ok   $DESC"; else fail=$((fail + 1)); echo "FAIL $DESC"; fi; }

seed_orca_host() { # <host> <enabled:0|1> <run_id> <repo_id_dot> <repo_id_app> <other_envs...>
  local host=$1 en=$2 rid=$3 rd=$4 ra=$5
  shift 5
  local envs_str="$*"
  FAKE_ORCA_OUT="$W/fake/orca-$host.json" \
  FAKE_ORCA_HOST="$host" \
  FAKE_ORCA_EN="$en" \
  FAKE_ORCA_RUN="$rid" \
  FAKE_ORCA_RD="$rd" \
  FAKE_ORCA_RA="$ra" \
  FAKE_ORCA_ENVS="$envs_str" \
  FAKE_ORCA_HOME="$W/home-$host" \
  python3 - <<'PY'
import json, os

host = os.environ["FAKE_ORCA_HOST"]
enabled = os.environ["FAKE_ORCA_EN"] == "1"
run_id = os.environ["FAKE_ORCA_RUN"]
rd = os.environ["FAKE_ORCA_RD"]
ra = os.environ["FAKE_ORCA_RA"]
envs = [e for e in os.environ["FAKE_ORCA_ENVS"].split() if e]
home = os.environ["FAKE_ORCA_HOME"]

names = [
    "fleet-watch",
    "wrap-up-daily",
    "board-sweep",
    "sync-team-skills-drift",
    "fleet-health-daily",
    "team-audit-daily",
    "team-audit-weekly",
    "weekly-update",
    "fleet-toolchain",
    "daily-program-1900",
]
autos = []
for idx, name in enumerate(names, 1):
    is_en = True if name == "wrap-up-daily" else (enabled if name not in ("sync-team-skills-drift", "weekly-update", "fleet-health-daily") else False)
    autos.append({
        "id": f"auto_{host}_{idx}",
        "name": name,
        "rrule": "0 0 * * *",
        "prompt": "old",
        "precheck": {"command": "old", "timeoutSeconds": 60},
        "enabled": is_en,
        "timezone": "",
    })

runs = {}
if run_id:
    runs[run_id] = {
        "id": run_id,
        "objective": f"Coordinated from {host}",
        "coordinator_handle": f"term_{host}",
        "homeRuntimeId": f"rt_{host}",
    }

dot_path = os.path.realpath(os.path.join(home, "GitHub", "dotfiles")) if os.path.exists(os.path.join(home, "GitHub", "dotfiles")) else os.path.join(home, "GitHub", "dotfiles")
app_path = os.path.realpath(os.path.join(home, "projects", "app")) if os.path.exists(os.path.join(home, "projects", "app")) else os.path.join(home, "projects", "app")

doc = {
    "runtime_id": f"rt_{host}",
    "automations": autos,
    "repos": [
        {"id": rd, "path": dot_path, "displayName": "dotfiles"},
        {"id": ra, "path": app_path, "displayName": "app"},
    ],
    "environments": [{"id": f"env_{e}", "name": e} for e in envs],
    "runs": runs,
    "run_create_count": 0,
}
with open(os.environ["FAKE_ORCA_OUT"], "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2)
PY
}

# Fresh world: bare origin, coordinator-a (coordinator) with 12 state files + fleet-config.json, backup-a and backup-b backups.
world() {
  W=$(mktemp -d "$base/w.XXXXXX")
  mkdir -p "$W/bin" "$W/fake"
  cat >"$W/bin/hostname" <<'EOF'
#!/usr/bin/env bash
echo "$FAKE_HOST"
EOF
  cat >"$W/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
state=${LC_STATE:-$FAKE_DIR/lc-${FAKE_HOST:-local}}
echo "launchctl $(basename "$state") $*" >>"$FAKE_DIR/launchctl.log"
touch "$state"
case "$1" in
  bootout) [ -e "$FAKE_DIR/stuck" ] || { grep -vx "${2##*/}" "$state" >"$state.n"; mv "$state.n" "$state"; } ;;
  bootstrap) basename "$3" .plist >>"$state" ;;
  print) grep -qx "${2##*/}" "$state" ;;
  *) cat "$state" ;;
esac
EOF
  cat >"$W/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl ${FAKE_HOST:-local} $*" >>"$FAKE_DIR/systemctl.log"
exit 0
EOF
  cat >"$W/bin/ps" <<'EOF'
#!/usr/bin/env bash
# Isolated fake ps: reads only test PIDs registered for $FAKE_HOST (never touches real host processes).
f="$FAKE_DIR/ps-${FAKE_HOST:-local}"
[ -f "$f" ] || exit 0
if [ "${1:-}" = "-p" ]; then
  pid=$2
  awk -v p="$pid" '$1 == p { $1=""; sub(/^ +/, ""); print }' "$f"
else
  cat "$f"
fi
EOF
  cat >"$W/bin/pkill" <<'EOF'
#!/usr/bin/env bash
echo "FORBIDDEN pkill $*" >>"$FAKE_DIR/pkill.log"
exit 99
EOF
  cat >"$W/bin/killall" <<'EOF'
#!/usr/bin/env bash
echo "FORBIDDEN killall $*" >>"$FAKE_DIR/pkill.log"
exit 99
EOF
  cat >"$W/bin/orca" <<'EOF'
#!/usr/bin/env python3
import json, os, sys

fake_dir = os.environ["FAKE_DIR"]
host = os.environ.get("FAKE_HOST", "local")
log_path = os.path.join(fake_dir, f"orca-{host}.log")
with open(log_path, "a", encoding="utf-8") as lf:
    lf.write(" ".join(sys.argv[1:]) + "\n")

args = sys.argv[1:]
env_target = host
clean = []
i = 0
while i < len(args):
    if args[i] == "--environment" and i + 1 < len(args):
        env_target = args[i + 1]
        i += 2
    else:
        clean.append(args[i])
        i += 1

store_path = os.path.join(fake_dir, f"orca-{env_target}.json")
if not os.path.exists(store_path):
    print(json.dumps({"ok": False, "error": {"code": "unreachable", "message": f"no store for {env_target}"}}))
    sys.exit(1)

with open(store_path, encoding="utf-8") as fh:
    doc = json.load(fh)

def save():
    with open(store_path, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, indent=2)

if clean[:1] == ["status"]:
    print(json.dumps({"ok": True, "result": {"runtime": {"reachable": True, "runtimeId": doc["runtime_id"]}}}))
    sys.exit(0)

if clean[:2] == ["repo", "list"]:
    print(json.dumps({"ok": True, "result": {"repos": doc.get("repos", [])}}))
    sys.exit(0)

if clean[:2] == ["environment", "list"]:
    print(json.dumps({"ok": True, "result": {"environments": doc.get("environments", [])}}))
    sys.exit(0)

if clean[:2] == ["automations", "list"]:
    print(json.dumps({"ok": True, "result": {"automations": doc.get("automations", [])}}))
    sys.exit(0)

if clean[:2] == ["automations", "create"]:
    row = {"id": f"auto_{host}_{len(doc['automations']) + 1}", "name": "", "rrule": "", "prompt": "", "precheck": {"command": "", "timeoutSeconds": 0}, "enabled": False, "timezone": ""}
    j = 2
    while j < len(clean):
        k = clean[j]
        if k == "--name": row["name"] = clean[j + 1]; j += 2
        elif k == "--trigger": row["rrule"] = clean[j + 1]; j += 2
        elif k == "--prompt": row["prompt"] = clean[j + 1]; j += 2
        elif k == "--precheck": row["precheck"]["command"] = clean[j + 1]; j += 2
        elif k == "--precheck-timeout": row["precheck"]["timeoutSeconds"] = int(clean[j + 1]); j += 2
        elif k == "--timezone": row["timezone"] = clean[j + 1]; j += 2
        elif k == "--enabled": row["enabled"] = True; j += 1
        elif k == "--disabled": row["enabled"] = False; j += 1
        elif k in ("--provider", "--repo", "--setup"): j += 2
        else: j += 1
    doc["automations"].append(row)
    save()
    print(json.dumps({"ok": True, "result": {"automation": row}}))
    sys.exit(0)

if clean[:2] == ["automations", "edit"]:
    aid = clean[2]
    row = next((a for a in doc["automations"] if a["id"] == aid), None)
    if not row:
        print(json.dumps({"ok": False, "error": {"code": "not_found"}}))
        sys.exit(1)
    j = 3
    while j < len(clean):
        k = clean[j]
        if k == "--trigger": row["rrule"] = clean[j + 1]; j += 2
        elif k == "--prompt": row["prompt"] = clean[j + 1]; j += 2
        elif k == "--precheck": row["precheck"]["command"] = clean[j + 1]; j += 2
        elif k == "--precheck-timeout": row["precheck"]["timeoutSeconds"] = int(clean[j + 1]); j += 2
        elif k == "--timezone": row["timezone"] = clean[j + 1]; j += 2
        elif k == "--enabled": row["enabled"] = True; j += 1
        elif k == "--disabled": row["enabled"] = False; j += 1
        else: j += 1
    save()
    print(json.dumps({"ok": True, "result": {"automation": row}}))
    sys.exit(0)

if clean[:2] == ["automations", "remove"]:
    aid = clean[2]
    doc["automations"] = [a for a in doc["automations"] if a["id"] != aid]
    save()
    print(json.dumps({"ok": True}))
    sys.exit(0)

if clean[:2] == ["orchestration", "run-show"]:
    rid = ""
    if "--id" in clean:
        rid = clean[clean.index("--id") + 1]
    run = doc.get("runs", {}).get(rid)
    if not run:
        print(json.dumps({"ok": False, "error": {"code": "run_not_found", "message": f"Run {rid} not found"}, "_meta": {"runtimeId": doc["runtime_id"]}}))
        sys.exit(1)
    print(json.dumps({"ok": True, "result": {"run": run}, "_meta": {"runtimeId": doc["runtime_id"]}}))
    sys.exit(0)

if clean[:2] == ["orchestration", "run-create"]:
    obj = ""
    if "--objective" in clean:
        obj = clean[clean.index("--objective") + 1]
    doc["run_create_count"] = int(doc.get("run_create_count", 0)) + 1
    new_id = f"run_local_{host}_{doc['run_create_count']}"
    run = {"id": new_id, "objective": obj, "coordinator_handle": "", "homeRuntimeId": doc["runtime_id"]}
    doc.setdefault("runs", {})[new_id] = run
    save()
    print(json.dumps({"ok": True, "result": {"run": run}, "_meta": {"runtimeId": doc["runtime_id"]}}))
    sys.exit(0)

print(json.dumps({"ok": False, "error": {"code": "unknown_command", "args": clean}}))
sys.exit(2)
EOF
  cat >"$W/bin/ssh" <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  case "$1" in -o) shift 2 ;; -*) shift ;; *) break ;; esac
done
host=$1; shift
echo "ssh $host $*" >>"$FAKE_DIR/ssh.log"
[ -e "$FAKE_DIR/down-$host" ] && exit 255
FAKE_HOST="$host" HOME="$FAKE_W/home-$host" LC_STATE="$FAKE_DIR/lc-$host" \
  ORCA_CLI_COMMAND="${SSH_ORCA_CLI:-$FAKE_W/bin/orca}" \
  "${SSH_SHELL:-sh}" -c "$*"
EOF
  chmod +x "$W/bin/"*
  git init -q --bare -b main "$W/origin.git"
  local h
  for h in coordinator-a backup-a backup-b; do
    mkdir -p "$W/home-$h/Library/LaunchAgents" "$W/home-$h/GitHub/dotfiles" "$W/home-$h/projects/app" "$W/home-$h/.claude/state"
    ln -sfn "$root/script" "$W/home-$h/GitHub/dotfiles/script"
    ln -sfn "$W/home-$h/GitHub/dotfiles" "$W/home-$h/dotfiles"
  done
  echo com.agent-state.sync >"$W/fake/lc-coordinator-a"
  echo com.agent-state.sync >"$W/fake/lc-backup-a"
  if [ "$(uname -s)" = Darwin ]; then
    for lbl in com.dotfiles.fleet-health-fast com.dotfiles.fleet-health-medium com.dotfiles.fleet-health-deep; do
      echo "$lbl" >>"$W/fake/lc-coordinator-a"
      printf '<plist>%s</plist>\n' "$lbl" >"$W/home-coordinator-a/Library/LaunchAgents/$lbl.plist"
    done
    echo com.dotfiles.coordinator-watch >>"$W/fake/lc-backup-a"
    printf '<plist>watch</plist>\n' >"$W/home-backup-a/Library/LaunchAgents/com.dotfiles.coordinator-watch.plist"
  fi
  seed_orca_host coordinator-a 1 run_coord_a_1 dot-id-a app-id-a backup-a backup-b
  seed_orca_host backup-a 0 "" dot-id-b app-id-b coordinator-a backup-b
  seed_orca_host backup-b 0 "" dot-id-c app-id-c coordinator-a backup-a

  local sa="$W/home-coordinator-a/agent-state" i
  mkdir -p "$sa/LaunchAgents" "$W/home-coordinator-a/live/mem" "$W/home-coordinator-a/live/state"
  cp -R "$src/sync.sh" "$src/scan.sh" "$src/excludes.txt" "$src/hooks" "$src/.gitignore" "$sa/"
  # shellcheck disable=SC2016
  printf 'memory $HOME/live/mem\nstate $HOME/live/state\nfleet-config.json $HOME/.claude/state/fleet-config.json\nzshenv.local $HOME/.zshenv.local\n' >"$sa/manifest.conf"
  cat >"$sa/coordinator.conf" <<'CONF'
# roles
repo https://github.com/owner/dotfiles.git dotfiles
repo https://github.com/owner/app.git projects/app
host coordinator-a
host backup-a
host backup-b
coordinator coordinator-a
backup backup-a
backup backup-b
CONF
  printf '<plist>__HOME__</plist>\n' >"$sa/LaunchAgents/com.agent-state.sync.plist"
  printf '<plist>__HOME__</plist>\n' >"$sa/LaunchAgents/com.elon.fleet-watch.plist"
  cat >"$W/home-coordinator-a/.claude/state/fleet-config.json" <<JSON
{
  "local_host": "coordinator-a",
  "runs": [{"id": "run_coord_a_1", "terminal": "term_coordinator-a", "waiter_pattern": "elon-wait\\\\.sh"}],
  "pr_watch": {"repos": ["owner/dotfiles", "owner/app"], "stuck_minutes": 30, "workflows": ["Checks", "Review"]},
  "issue_scan": {
    "enabled": true,
    "host": "local",
    "repos": ["owner/dotfiles", "owner/app"],
    "pr_repos": ["owner/dotfiles", "owner/app"],
    "run": "run_coord_a_1",
    "from_terminal": "term_coordinator-a",
    "repo_roots": {"owner/dotfiles": "$W/home-coordinator-a/dotfiles", "owner/app": "$W/home-coordinator-a/projects/app"}
  },
  "repo_roots": ["$W/home-coordinator-a/dotfiles", "$W/home-coordinator-a/projects/app"],
  "worker_placement": {
    "order": ["coordinator-a", "backup-a", "backup-b"],
    "repos": {
      "coordinator-a": {"dot-id-a": "id:dot-id-a", "owner/dotfiles": "id:dot-id-a", "app-id-a": "id:app-id-a", "owner/app": "id:app-id-a"},
      "backup-a": {"dot-id-a": "id:dot-id-b", "owner/dotfiles": "id:dot-id-b", "app-id-a": "id:app-id-b", "owner/app": "id:app-id-b"}
    }
  },
  "babysit": {"per_pass_cap": 4, "run": "run_coord_a_1", "from_terminal": "term_coordinator-a", "standing_verifier": {"enabled": true, "hosts": ["auto"]}},
  "work_order": {"min_active": 12, "target_workers": 18, "max_workers": 18}
}
JSON
  cp "$W/home-coordinator-a/.claude/state/fleet-config.json" "$sa/fleet-config.json"
  echo A-own >"$sa/zshenv.local"
  echo note >"$W/home-coordinator-a/live/mem/m.md"
  for i in $(seq 12); do echo "state $i" >"$W/home-coordinator-a/live/state/f$i.md"; done
  git -C "$sa" init -q -b main
  git -C "$sa" remote add origin "$W/origin.git"
  git -C "$sa" add -A && git -C "$sa" commit -q --no-verify -m seed && git -C "$sa" push -q origin main
  cp "$sa/zshenv.local" "$W/home-coordinator-a/.zshenv.local"
  FAKE_HOST=coordinator-a HOME="$W/home-coordinator-a" FAKE_DIR="$W/fake" FAKE_W="$W" PATH="$W/bin:$PATH" \
    AGENT_STATE_SKIP_LAUNCHCTL=1 ORCA_CLI_COMMAND="$W/bin/orca" \
    bash "$sa/sync.sh" push >"$W/seed.out" 2>&1 || cat "$W/seed.out"
}

clone_for() { # host
  git clone -q -b main "$W/origin.git" "$W/home-$1/agent-state"
}

# run <host> <args...>: the takeover script as that host
tk() {
  local h=$1; shift
  FAKE_HOST=$h HOME="$W/home-$h" FAKE_DIR="$W/fake" FAKE_W="$W" PATH="$W/bin:$PATH" \
    AGENT_STATE_SKIP_LAUNCHCTL=${SKIP:-1} \
    ORCA_CLI_COMMAND="${TK_ORCA_CLI:-$W/bin/orca}" \
    FLEET_ORCA_APP_BIN="${TK_ORCA_APP_BIN:-$W/no-app-bin}" \
    bash "$script" "$@" >"$W/out" 2>&1
  rc=$?
}

sync_as() { # host args
  local h=$1; shift
  FAKE_HOST=$h HOME="$W/home-$h" FAKE_DIR="$W/fake" FAKE_W="$W" PATH="$W/bin:$PATH" \
    AGENT_STATE_SKIP_LAUNCHCTL=1 ORCA_CLI_COMMAND="$W/bin/orca" \
    bash "$W/home-$h/agent-state/sync.sh" "$@" >"$W/sout" 2>&1
  rc=$?
}

ohead() { git --git-dir="$W/origin.git" rev-parse main; }
oconf() { git --git-dir="$W/origin.git" show main:coordinator.conf; }
ocoord() { oconf | awk '$1 == "coordinator" { print $2 }'; }
ok() { eval "$1"; }
out_has() { grep -q -- "$1" "$W/out"; }
orca_auto_enabled() { # <host> <name> -> prints 1 or 0
  python3 - "$W/fake/orca-$1.json" "$2" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
row = next((a for a in doc["automations"] if a["name"] == sys.argv[2]), None)
print("1" if row and row.get("enabled") else "0")
PY
}

# 1. Full takeover with old host reachable: fencing, handoff-runner stop by PID, automation/LaunchAgent flip,
#    complete fleet-watch-elon.json with realpath repo_roots, worker_placement.repos, fresh local Orca run,
#    fleet-config.json local_host update, and ~/.config/fleet-watch/config.json symlink.
world; clone_for backup-a
# Seed partial/stale fleet-watch-elon.json on backup-a (reproducing the 2026-12-27 failover gap).
printf '{"local_host":"backup-a","runs":[{"id":"run_coord_a_1"}],"issue_scan":{"enabled":true}}\n' >"$W/home-backup-a/.claude/state/fleet-watch-elon.json"
# Start two isolated dummy handoff-runner --loop processes on coordinator-a (one via pidfile, one via ps only),
# plus one unrelated process that mentions handoff-runner.sh without --loop.
mkdir -p "$W/home-coordinator-a/.local/state/agent-team"
sleep 60 &
hr_pid1=$!
sleep 60 &
hr_pid2=$!
sleep 60 &
hr_unrelated=$!
printf '%s term_coordinator-a\n' "$hr_pid1" >"$W/home-coordinator-a/.local/state/agent-team/handoff-queue.jsonl.runner.pid"
printf '%s bash %s/script/handoff-runner.sh --loop\n%s bash %s/script/handoff-runner.sh --loop\n%s vim %s/script/handoff-runner.sh\n' \
  "$hr_pid1" "$root" "$hr_pid2" "$root" "$hr_unrelated" "$root" >"$W/fake/ps-coordinator-a"

before=$(ohead)
tk backup-a --yes
DESC="takeover with the old host reachable exits 0"; check test "$rc" -eq 0
DESC="origin now names this host as coordinator"; check test "$(ocoord)" = backup-a
DESC="the old coordinator becomes a backup in this host's slot"
check test "$(oconf | awk '$1 == "backup" { printf "%s ", $2 }')" = "coordinator-a backup-b "
DESC="the fence commit changes only coordinator.conf"
fence_sha=$(git --git-dir="$W/origin.git" log --grep='takes over' -n 1 --format=%H)
check test "$(git --git-dir="$W/origin.git" diff-tree --no-commit-id --name-only -r "$fence_sha")" = coordinator.conf
DESC="old host sync is stopped over ssh"
check test "$(grep -c com.agent-state.sync "$W/fake/lc-coordinator-a")" -eq 0
DESC="output says old host sync stopped"; check out_has 'old host sync stopped'
DESC="old host handoff-runner pidfile process was stopped by PID"
check ok '! kill -0 "$hr_pid1" 2>/dev/null'
DESC="old host handoff-runner ps-discovered process was stopped by PID"
check ok '! kill -0 "$hr_pid2" 2>/dev/null'
DESC="unrelated process mentioning handoff-runner.sh without --loop was NOT killed"
check ok 'kill -0 "$hr_unrelated" 2>/dev/null'
kill "$hr_unrelated" 2>/dev/null || true
wait "$hr_unrelated" 2>/dev/null || true
DESC="old host handoff-runner pidfile was removed"
check test ! -e "$W/home-coordinator-a/.local/state/agent-team/handoff-queue.jsonl.runner.pid"
DESC="pkill and killall were never invoked"; check test ! -e "$W/fake/pkill.log"
DESC="live state is restored from the repo"
check test "$(ls "$W/home-backup-a/live/state" | wc -l | tr -d ' ')" -eq 12 -a -f "$W/home-backup-a/live/mem/m.md"
DESC="the first push passes the shrink guard"; check ok 'test ! -e "$W/home-backup-a/agent-state/.sync-refused" && grep -Eq "pushed|no changes" "$W/out"'
DESC="output shows the push result and the owner steps"; check out_has 'Orca pairing'
DESC=".sync-ok exists"; check test -e "$W/home-backup-a/agent-state/.sync-ok"
DESC="com.agent-state.sync.plist is installed and legacy com.elon.fleet-watch.plist is not"
check ok 'test -f "$W/home-backup-a/Library/LaunchAgents/com.agent-state.sync.plist" && test ! -e "$W/home-backup-a/Library/LaunchAgents/com.elon.fleet-watch.plist"'

# Automation flip assertions (both hosts)
DESC="new coordinator enabled fleet-watch, team-audit-daily, team-audit-weekly, board-sweep, fleet-toolchain, daily-program-1900"
check ok 'test "$(orca_auto_enabled backup-a fleet-watch)" = 1 \
  -a "$(orca_auto_enabled backup-a team-audit-daily)" = 1 \
  -a "$(orca_auto_enabled backup-a team-audit-weekly)" = 1 \
  -a "$(orca_auto_enabled backup-a board-sweep)" = 1 \
  -a "$(orca_auto_enabled backup-a fleet-toolchain)" = 1 \
  -a "$(orca_auto_enabled backup-a daily-program-1900)" = 1'
DESC="old coordinator disabled coordinator-only automations while keeping wrap-up-daily enabled"
check ok 'test "$(orca_auto_enabled coordinator-a fleet-watch)" = 0 \
  -a "$(orca_auto_enabled coordinator-a team-audit-daily)" = 0 \
  -a "$(orca_auto_enabled coordinator-a team-audit-weekly)" = 0 \
  -a "$(orca_auto_enabled coordinator-a board-sweep)" = 0 \
  -a "$(orca_auto_enabled coordinator-a fleet-toolchain)" = 0 \
  -a "$(orca_auto_enabled coordinator-a daily-program-1900)" = 0 \
  -a "$(orca_auto_enabled coordinator-a wrap-up-daily)" = 1'
DESC="install-fleet-automations.sh --dry-run --install ran before --install on both hosts"
check ok 'out_has "would update fleet-watch" && out_has "fleet-watch updated"'
if [ "$(uname -s)" = Darwin ]; then
  DESC="new coordinator installed fleet-health-{fast,medium,deep} and removed coordinator-watch"
  check ok 'test -f "$W/home-backup-a/Library/LaunchAgents/com.dotfiles.fleet-health-fast.plist" \
    -a -f "$W/home-backup-a/Library/LaunchAgents/com.dotfiles.fleet-health-medium.plist" \
    -a -f "$W/home-backup-a/Library/LaunchAgents/com.dotfiles.fleet-health-deep.plist" \
    -a ! -e "$W/home-backup-a/Library/LaunchAgents/com.dotfiles.coordinator-watch.plist"'
  DESC="old coordinator installed coordinator-watch and removed fleet-health-{fast,medium,deep}"
  check ok 'test -f "$W/home-coordinator-a/Library/LaunchAgents/com.dotfiles.coordinator-watch.plist" \
    -a ! -e "$W/home-coordinator-a/Library/LaunchAgents/com.dotfiles.fleet-health-fast.plist" \
    -a ! -e "$W/home-coordinator-a/Library/LaunchAgents/com.dotfiles.fleet-health-medium.plist" \
    -a ! -e "$W/home-coordinator-a/Library/LaunchAgents/com.dotfiles.fleet-health-deep.plist"'
fi

# fleet-watch-elon.json, fleet-config.json, symlink, realpath repo_roots, worker_placement.repos, fresh local Orca run
DESC="fleet-watch-elon.json has complete config, realpath repo_roots, local/remote repo IDs and fresh local run"
check python3 - "$W/home-backup-a/.claude/state/fleet-watch-elon.json" "$W/home-backup-a/.claude/state/fleet-config.json" "$W/home-backup-a/.config/fleet-watch/config.json" "$W/home-backup-a/GitHub/dotfiles" "$W/home-backup-a/dotfiles" <<'PY'
import json, os, sys

fw_p, fc_p, stub_p, dot_real, dot_link = sys.argv[1:6]
fw = json.load(open(fw_p))
fc = json.load(open(fc_p))

assert fw["local_host"] == "backup-a", fw["local_host"]
assert fc["local_host"] == "backup-a", fc["local_host"]
assert os.path.islink(stub_p) and os.path.realpath(stub_p) == os.path.realpath(fw_p)
assert set(fw["pr_watch"]["repos"]) >= {"owner/dotfiles", "owner/app"}, fw["pr_watch"]
assert set(fw["issue_scan"]["repos"]) >= {"owner/dotfiles", "owner/app"}, fw["issue_scan"]
assert fw["babysit"]["per_pass_cap"] == 4, fw["babysit"]
assert fw["work_order"]["target_workers"] == 18, fw["work_order"]
# Symlink resolved to realpath (never left as symlink path)
assert os.path.realpath(dot_real) in fw["repo_roots"], fw["repo_roots"]
assert dot_link not in fw["repo_roots"], fw["repo_roots"]
assert fw["issue_scan"]["repo_roots"]["owner/dotfiles"] == os.path.realpath(dot_real), fw["issue_scan"]["repo_roots"]
# worker_placement.repos mapped for both local and remote Orca repo IDs
wp_repos = fw["worker_placement"]["repos"]
assert wp_repos["backup-a"]["dot-id-b"] == "id:dot-id-b", wp_repos["backup-a"]
assert wp_repos["backup-a"]["owner/dotfiles"] == "id:dot-id-b", wp_repos["backup-a"]
assert wp_repos["coordinator-a"]["dot-id-b"] == "id:dot-id-a", wp_repos["coordinator-a"]
assert wp_repos["coordinator-a"]["owner/dotfiles"] == "id:dot-id-a", wp_repos["coordinator-a"]
# Fresh local run created because run_coord_a_1 was not homed locally
assert fw["runs"][0]["id"] == "run_local_backup-a_1", fw["runs"]
assert fw["issue_scan"]["run"] == "run_local_backup-a_1", fw["issue_scan"]
assert fw["babysit"]["run"] == "run_local_backup-a_1", fw["babysit"]
assert fw["babysit"]["from_terminal"] == "", fw["babysit"]
PY

# Rerun on backup-a is idempotent and does not create a second Orca run
tk backup-a --yes
DESC="rerun on new coordinator is idempotent and reuses the local Orca run"
check python3 - "$W/fake/orca-backup-a.json" "$W/home-backup-a/.claude/state/fleet-watch-elon.json" <<'PY'
import json, sys
orca_doc = json.load(open(sys.argv[1]))
fw = json.load(open(sys.argv[2]))
assert orca_doc["run_create_count"] == 1, orca_doc["run_create_count"]
assert fw["runs"][0]["id"] == "run_local_backup-a_1", fw["runs"]
PY

# 12. Hand back to the old host
tk coordinator-a --yes
DESC="hand back from B to A with the same command works"; check test "$rc" -eq 0 -a "$(ocoord)" = coordinator-a
DESC="after hand back the other host is a backup again"; check test "$(oconf | grep -c '^backup backup-a$')" -eq 1
sync_as backup-a push
DESC="after hand back the previous coordinator's push is refused"; check test "$rc" -eq 1 -a "$(grep -c 'coordinator refused: this host is not coordinator-a' "$W/sout")" -eq 1

# 2 and 3. Old host unreachable over SSH, then it returns
world; clone_for backup-a; touch "$W/fake/down-coordinator-a"
tk backup-a --yes
DESC="takeover with the old host unreachable passes"; check test "$rc" -eq 0 -a "$(ocoord)" = backup-a
DESC="output says fenced by coordinator.conf with explicit warning naming skipped remote steps"
check ok 'out_has "old host unreachable, fenced by coordinator.conf" && out_has "WARNING:" && out_has "handoff-runner.sh"'
DESC="final summary repeats skipped old-host warning and prints --demote-old retry command"
check ok 'awk "/Warnings \\(old-host shutdown incomplete\\):/,/Left for the owner:/" "$W/out" | grep -q "old host unreachable" && out_has -- "--demote-old coordinator-a"'
rm "$W/fake/down-coordinator-a"
echo newer >"$W/home-coordinator-a/live/mem/new.md"
before=$(ohead); live_before=$(cd "$W/home-coordinator-a/live" && find . -type f | sort | xargs cat | shasum)
sync_as coordinator-a push
DESC="the returning old host's push is refused"; check test "$rc" -eq 1 -a "$(grep -c '^coordinator refused: this host is not backup-a$' "$W/sout")" -eq 1
DESC="origin is unchanged by the returning host"; check test "$(ohead)" = "$before"
DESC="the returning host's live files are intact"
check test "$(cd "$W/home-coordinator-a/live" && find . -type f | sort | xargs cat | shasum)" = "$live_before" -a -f "$W/home-coordinator-a/live/mem/new.md"
DESC="the returning host's repo is untouched"; check test -z "$(git -C "$W/home-coordinator-a/agent-state" status --porcelain)"
# Re-running after the old host comes back finishes old-host demotion automatically.
mkdir -p "$W/home-coordinator-a/.local/state/agent-team"
sleep 60 &
hr_ret=$!
printf '%s term_coordinator-a\n' "$hr_ret" >"$W/home-coordinator-a/.local/state/agent-team/handoff-queue.jsonl.runner.pid"
printf '%s bash %s/script/handoff-runner.sh --loop\n' "$hr_ret" "$root" >"$W/fake/ps-coordinator-a"
tk backup-a --yes
DESC="rerun after old host returns finishes demotion (stops runner, flips automations, no incomplete warning)"
check ok 'test "$rc" -eq 0 && ! kill -0 "$hr_ret" 2>/dev/null && test "$(orca_auto_enabled coordinator-a fleet-watch)" = 0 && ! out_has "Warnings (old-host shutdown incomplete):"'
kill "$hr_ret" 2>/dev/null || true

# 4. Not a backup
world; mkdir -p "$W/home-stranger/Library/LaunchAgents"; git clone -q -b main "$W/origin.git" "$W/home-stranger/agent-state"
before=$(ohead); tk stranger --yes
DESC="a host without a backup line is refused"; check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "not a backup"'

# 5. Missing --yes and --dry-run
world; clone_for backup-a; before=$(ohead); tk backup-a
DESC="missing --yes refuses after printing the plan"; check test "$rc" -eq 1 -a "$(ohead)" = "$before"
DESC="the plan is printed"; check out_has 'fence'
tk backup-a --dry-run
DESC="--dry-run changes nothing, runs automation dry-run preview, and exits 0"
check ok 'test "$rc" -eq 0 -a "$(ohead)" = "$before" -a -z "$(ls "$W/home-backup-a/live" 2>/dev/null)" \
  -a ! -e "$W/home-backup-a/.config/fleet-watch/config.json" \
  -a "$(orca_auto_enabled backup-a fleet-watch)" = 0 \
  && out_has "would update fleet-watch" && out_has "would create fresh local Orca run"'

# 6. Earlier backup reachable
world; clone_for backup-b; before=$(ohead); TK_ORCA_CLI="$W/bin/no-such-orca" SSH_ORCA_CLI="$W/bin/no-such-orca" tk backup-b --yes
DESC="an earlier backup that answers ssh blocks the takeover"; check test "$rc" -eq 1 -a "$(ohead)" = "$before"
DESC="the warning names the earlier backup and --skip-order"; check ok 'out_has backup-a && out_has -- --skip-order'
TK_ORCA_CLI="$W/bin/no-such-orca" SSH_ORCA_CLI="$W/bin/no-such-orca" tk backup-b --yes --skip-order
DESC="--skip-order lets it continue"; check test "$rc" -eq 0 -a "$(ocoord)" = backup-b
world; clone_for backup-b; touch "$W/fake/down-backup-a"; TK_ORCA_CLI="$W/bin/no-such-orca" SSH_ORCA_CLI="$W/bin/no-such-orca" tk backup-b --yes
DESC="an earlier backup that is off does not block"; check test "$rc" -eq 0 -a "$(ocoord)" = backup-b

# 7. Rejected push retries once
world; clone_for backup-a
printf '#!/bin/sh\n[ -e "%s/rejected" ] && exit 0\ntouch "%s/rejected"\necho "rejected once" >&2\nexit 1\n' "$W" "$W" >"$W/origin.git/hooks/pre-receive"
chmod +x "$W/origin.git/hooks/pre-receive"
TK_ORCA_CLI="$W/bin/no-such-orca" SSH_ORCA_CLI="$W/bin/no-such-orca" tk backup-a --yes
DESC="a rejected fence push is retried once and succeeds"; check ok 'test "$rc" -eq 0 -a "$(ocoord)" = backup-a && out_has "retry"'
DESC="the retry leaves one fence commit"; check test "$(git --git-dir="$W/origin.git" log --oneline | grep -c 'takes over')" -eq 1
world; clone_for backup-a
printf '#!/bin/sh\necho "always rejected" >&2\nexit 1\n' >"$W/origin.git/hooks/pre-receive"; chmod +x "$W/origin.git/hooks/pre-receive"
before=$(ohead); TK_ORCA_CLI="$W/bin/no-such-orca" SSH_ORCA_CLI="$W/bin/no-such-orca" tk backup-a --yes
DESC="a second rejection stops with the state and next command"; check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "Next"'

# 8. Rerun after a stop at step 5 is safe and ACTUALLY finishes old-host demotion
world; clone_for backup-a; touch "$W/fake/stuck"
mkdir -p "$W/home-coordinator-a/.local/state/agent-team"
sleep 60 &
s8_pid1=$!
sleep 60 &
s8_pid2=$!
printf '%s term_coordinator-a\n' "$s8_pid1" >"$W/home-coordinator-a/.local/state/agent-team/handoff-queue.jsonl.runner.pid"
printf '%s bash %s/script/handoff-runner.sh --loop\n%s bash %s/script/handoff-runner.sh --loop\n' \
  "$s8_pid1" "$root" "$s8_pid2" "$root" >"$W/fake/ps-coordinator-a"
tk backup-a --yes
DESC="old host sync still loaded stops at step 5"; check ok 'test "$rc" -eq 1 -a "$(ocoord)" = backup-a && out_has "step 5" && out_has "Next"'
DESC="step 5 stop left old host runner running until re-run"
check ok 'kill -0 "$s8_pid1" 2>/dev/null && test "$(orca_auto_enabled coordinator-a fleet-watch)" = 1'
after_fence=$(ohead); rm "$W/fake/stuck"
tk backup-a --yes
DESC="rerun says this host is already the coordinator, finishes demotion, and exits 0"
check ok 'test "$rc" -eq 0 && out_has "already the coordinator" && out_has "demotion is incomplete"'
DESC="rerun actually stopped old host handoff-runner --loop PIDs and removed pidfile"
check ok '! kill -0 "$s8_pid1" 2>/dev/null && ! kill -0 "$s8_pid2" 2>/dev/null && test ! -e "$W/home-coordinator-a/.local/state/agent-team/handoff-queue.jsonl.runner.pid"'
DESC="rerun actually flipped old host coordinator-only automations off while keeping wrap-up-daily on"
check ok 'test "$(orca_auto_enabled coordinator-a fleet-watch)" = 0 \
  -a "$(orca_auto_enabled coordinator-a team-audit-daily)" = 0 \
  -a "$(orca_auto_enabled coordinator-a team-audit-weekly)" = 0 \
  -a "$(orca_auto_enabled coordinator-a board-sweep)" = 0 \
  -a "$(orca_auto_enabled coordinator-a fleet-toolchain)" = 0 \
  -a "$(orca_auto_enabled coordinator-a daily-program-1900)" = 0 \
  -a "$(orca_auto_enabled coordinator-a wrap-up-daily)" = 1'
DESC="rerun adds no commit before the sync push"; check test "$(git --git-dir="$W/origin.git" log --oneline "$after_fence"..main | grep -vc 'sync backup-a')" -eq 0
DESC="rerun restored live state"; check test "$(ls "$W/home-backup-a/live/state" | wc -l | tr -d ' ')" -eq 12
: >"$W/fake/ssh.log"
tk backup-a --yes
DESC="a third run is safe too and skips redundant old-host demotion"
check ok 'test "$rc" -eq 0 && ! grep -q "install-fleet-automations" "$W/fake/ssh.log"'
kill "$s8_pid1" "$s8_pid2" 2>/dev/null || true

# 9. Own .zshenv.local kept
world; clone_for backup-a; echo B-own >"$W/home-backup-a/.zshenv.local"
TK_ORCA_CLI="$W/bin/no-such-orca" SSH_ORCA_CLI="$W/bin/no-such-orca" tk backup-a --yes
DESC=".zshenv.local on this host is kept"; check test "$(cat "$W/home-backup-a/.zshenv.local")" = B-own
world; clone_for backup-a; TK_ORCA_CLI="$W/bin/no-such-orca" SSH_ORCA_CLI="$W/bin/no-such-orca" tk backup-a --yes
DESC="without an own .zshenv.local the restored one stays"; check test "$(cat "$W/home-backup-a/.zshenv.local")" = A-own

# 10. Only fake launchctl ran (never touches real host launchd) and com.elon.fleet-watch.plist is never installed
world; clone_for backup-a; : >"$W/fake/launchctl.log"; SKIP=0 tk backup-a --yes
DESC="launchctl bootstraps com.agent-state.sync.plist and never com.elon.fleet-watch.plist"
check ok 'grep -q " bootstrap .*com.agent-state.sync.plist" "$W/fake/launchctl.log" && ! grep -q "com.elon.fleet-watch.plist" "$W/fake/launchctl.log"'
DESC="only the fake launchctl ran (state files are in the fixture)"; check test "$(grep -c '^launchctl lc-' "$W/fake/launchctl.log")" -eq "$(wc -l <"$W/fake/launchctl.log" | tr -d ' ')"

# 11. Orca CLI unavailable still completes fencing, warns explicitly, and validates local coordinator state
world; clone_for backup-a
TK_ORCA_CLI="$W/bin/no-such-orca" tk backup-a --yes
DESC="Orca CLI unavailable still completes fencing and exits 0 with valid local state"
check ok 'test "$rc" -eq 0 -a "$(ocoord)" = backup-a && out_has "WARNING: Orca CLI unavailable" \
  && test -L "$W/home-backup-a/.config/fleet-watch/config.json" \
  && test -f "$W/home-backup-a/.claude/state/fleet-watch-elon.json"'

# 13. Missing or invalid coordinator.conf exits non-zero before modifying any files
world; clone_for backup-a
git -C "$W/home-coordinator-a/agent-state" rm -q coordinator.conf
git -C "$W/home-coordinator-a/agent-state" commit -q --no-verify -m "drop conf"
git -C "$W/home-coordinator-a/agent-state" push -q origin main
before=$(ohead)
tk backup-a --yes
DESC="missing coordinator.conf exits non-zero before modifying files"
check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" -a ! -e "$W/home-backup-a/.claude/state/fleet-watch-elon.json" && out_has "missing coordinator.conf"'

world; clone_for backup-a
printf 'backup backup-a\n' >"$W/home-coordinator-a/agent-state/coordinator.conf"
git -C "$W/home-coordinator-a/agent-state" commit -q --no-verify -m "bad conf" coordinator.conf
git -C "$W/home-coordinator-a/agent-state" push -q origin main
before=$(ohead)
tk backup-a --yes
DESC="invalid coordinator.conf (missing coordinator line) exits non-zero before modifying files"
check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" -a ! -e "$W/home-backup-a/.claude/state/fleet-watch-elon.json" && out_has "invalid coordinator.conf"'

# 14. Corrupt local fleet-watch-elon.json is refused BEFORE fencing or touching the old host
world; clone_for backup-a
printf '{not valid json\n' >"$W/home-backup-a/.claude/state/fleet-watch-elon.json"
before=$(ohead)
tk backup-a --yes
DESC="corrupt local fleet-watch-elon.json exits non-zero before fencing or stopping old host"
check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" -a "$(grep -c com.agent-state.sync "$W/fake/lc-coordinator-a")" -eq 1 && out_has "invalid JSON"'

# 15. Unpushed commits or a dirty tree stop the takeover before the fence
world; clone_for backup-a
git -C "$W/home-backup-a/agent-state" commit -q --allow-empty --no-verify -m local-only
before=$(ohead); tk backup-a --yes
DESC="unpushed local commits refuse and are printed"; check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "local-only"'
world; clone_for backup-a; echo x >"$W/home-backup-a/agent-state/stray.txt"
before=$(ohead); tk backup-a --yes
DESC="a dirty tree refuses and is printed"; check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "stray.txt"'

# 16. Multi-PID stop_remote_handoff_runner under zsh (no word-splitting bug) and narrow --loop matching
if command -v zsh >/dev/null 2>&1; then
  world; clone_for backup-a
  mkdir -p "$W/home-coordinator-a/.local/state/agent-team"
  sleep 60 &
  z_pid1=$!
  sleep 60 &
  z_pid2=$!
  sleep 60 &
  z_unrelated=$!
  printf '%s term_coordinator-a\n' "$z_pid1" >"$W/home-coordinator-a/.local/state/agent-team/handoff-queue.jsonl.runner.pid"
  printf '%s bash %s/script/handoff-runner.sh --loop\n%s bash %s/script/handoff-runner.sh --loop\n%s claude -p "inspect handoff-runner.sh"\n' \
    "$z_pid1" "$root" "$z_pid2" "$root" "$z_unrelated" >"$W/fake/ps-coordinator-a"
  SSH_SHELL=zsh tk backup-a --yes
  DESC="zsh remote shell stops multiple handoff-runner --loop PIDs and removes pidfile"
  check ok 'test "$rc" -eq 0 && ! kill -0 "$z_pid1" 2>/dev/null && ! kill -0 "$z_pid2" 2>/dev/null && test ! -e "$W/home-coordinator-a/.local/state/agent-team/handoff-queue.jsonl.runner.pid"'
  DESC="zsh remote shell leaves unrelated process mentioning handoff-runner.sh without --loop running"
  check ok 'kill -0 "$z_unrelated" 2>/dev/null'
  kill "$z_pid1" "$z_pid2" "$z_unrelated" 2>/dev/null || true
  wait "$z_pid1" "$z_pid2" "$z_unrelated" 2>/dev/null || true
else
  echo "SKIP: zsh not installed, zsh runner-stop case not run"
fi

# 17. --demote-old rejects self hostname
world; clone_for backup-a
before=$(ohead); tk backup-a --yes --demote-old backup-a
DESC="--demote-old refuses the current host hostname"
check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "cannot be this host"'

# 18. --dry-run preserves piped coordinator.conf even without timeout/gtimeout (bash fallback)
world; clone_for backup-a
mkdir -p "$W/no-timeout-bin"
IFS=: read -r -a _path_dirs <<<"$PATH"
for _d in "${_path_dirs[@]}"; do
  [ -d "$_d" ] || continue
  for _e in "$_d"/*; do
    [ -x "$_e" ] || continue
    _n=$(basename "$_e")
    case "$_n" in timeout|gtimeout) continue ;; esac
    [ -e "$W/no-timeout-bin/$_n" ] || ln -sf "$_e" "$W/no-timeout-bin/$_n"
  done
done
FAKE_HOST=backup-a HOME="$W/home-backup-a" FAKE_DIR="$W/fake" FAKE_W="$W" \
  PATH="$W/bin:$W/no-timeout-bin" \
  AGENT_STATE_SKIP_LAUNCHCTL=1 \
  ORCA_CLI_COMMAND="$W/bin/orca" \
  FLEET_ORCA_APP_BIN="$W/no-app-bin" \
  bash "$script" --dry-run >"$W/out" 2>&1
rc=$?
DESC="--dry-run remote automation preview succeeds without timeout/gtimeout"
check ok 'test "$rc" -eq 0 && ! out_has "WARNING: remote install-fleet-automations.sh" && out_has "would update fleet-watch"'

# 19. When babysit.run and babysit.from_terminal are unset, takeover leaves them unset
world; clone_for backup-a
python3 - "$W/home-coordinator-a/.claude/state/fleet-config.json" "$W/home-coordinator-a/agent-state/fleet-config.json" <<'PY'
import json, sys
for p in sys.argv[1:]:
    doc = json.load(open(p))
    doc["babysit"].pop("run", None)
    doc["babysit"].pop("from_terminal", None)
    json.dump(doc, open(p, "w"), indent=2)
PY
git -C "$W/home-coordinator-a/agent-state" commit -q --no-verify -m "drop babysit run" fleet-config.json
git -C "$W/home-coordinator-a/agent-state" push -q origin main
tk backup-a --yes
DESC="unset babysit.run and babysit.from_terminal stay unset after takeover"
check python3 - "$W/home-backup-a/.claude/state/fleet-watch-elon.json" <<'PY'
import json, sys
fw = json.load(open(sys.argv[1]))
assert "run" not in fw["babysit"], fw["babysit"]
assert "from_terminal" not in fw["babysit"], fw["babysit"]
PY

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
