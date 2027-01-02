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
unset XDG_CONFIG_HOME XDG_STATE_HOME # CI sets one, and every fake home must keep its own files

base=$(mktemp -d)
trap 'xargs kill -KILL <"$base/spawned" 2>/dev/null; rm -rf "$base"' EXIT
: >"$base/spawned"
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
check() { if "$@"; then pass=$((pass + 1)); echo "ok   $DESC"; else fail=$((fail + 1)); echo "FAIL $DESC"; tail -n 12 "$W/out" 2>/dev/null | sed "s/^/     | /"; fi; }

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
    "self-regression-bottleneck",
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
# The real ps, limited to the processes this test started for $FAKE_HOST. A real runner on this machine is never seen.
echo "    1 /sbin/launchd"
[ -f "$FAKE_DIR/pids-$FAKE_HOST" ] || exit 0
while read -r pid; do /bin/ps -ww -o pid= -o args= -p "$pid"; done <"$FAKE_DIR/pids-$FAKE_HOST"
exit 0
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
        elif k == "--disabled":
            if row["name"] not in doc.get("stuck_enabled", []):
                row["enabled"] = False
            j += 1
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
    if run.get("error"):
        print(json.dumps({"ok": False, "error": {"code": run["error"], "message": "test"}, "_meta": {"runtimeId": doc["runtime_id"]}}))
        sys.exit(1)
    print(json.dumps({"ok": True, "result": {"run": run}, "_meta": {"runtimeId": doc["runtime_id"]}}))
    sys.exit(0)

if clean[:2] == ["orchestration", "run-create"]:
    obj = ""
    if "--objective" in clean:
        obj = clean[clean.index("--objective") + 1]
    doc["run_create_count"] = int(doc.get("run_create_count", 0)) + 1
    new_id = f"run_local_{host}_{doc['run_create_count']}"
    run = {"id": new_id, "objective": obj, "coordinator_handle": f"term_{host}"}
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
    ln -sfn "$root/systemd" "$W/home-$h/GitHub/dotfiles/systemd" # the installer reads it on Linux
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

# Real processes that look like the runner. Started from a subshell, so a stopped one is reaped at once.
spawn() { # host, script name, args... ; prints the pid
  local h=$1 dir="$W/home-$1/run" name=$2 pid
  shift 2
  mkdir -p "$dir"
  if [ "${IGNORE_TERM:-0}" = 1 ]; then printf 'trap "" TERM\ntouch "$0.ready"\n' >"$dir/$name"; else : >"$dir/$name"; fi
  echo 'while :; do sleep 0.2; done' >>"$dir/$name"
  pid=$(bash "$dir/$name" "$@" >/dev/null 2>&1 & echo $!)
  echo "$pid" >>"$W/fake/pids-$h"
  echo "$pid" >>"$base/spawned"
  echo "$pid"
}
alive() { kill -0 "$1" 2>/dev/null; }
runner_pidfile() { echo "$W/home-$1/.local/state/agent-team/handoff-queue.jsonl.runner.pid"; }
put_pidfile() { mkdir -p "$(dirname "$(runner_pidfile "$1")")"; echo "$2 term_$1" >"$(runner_pidfile "$1")"; }
pending() { cat "$W/home-$1/.local/state/agent-team/takeover-decommission-pending" 2>/dev/null; }
pending_file() { echo "$W/home-$1/.local/state/agent-team/takeover-decommission-pending"; }
autos_are() { # host, 0 or 1, names...
  local h=$1 want=$2 n
  shift 2
  for n in "$@"; do [ "$(orca_auto_enabled "$h" "$n")" = "$want" ] || { echo "  $n on $h is not $want"; return 1; }; done
}
COORD_ONLY="fleet-watch board-sweep team-audit-daily team-audit-weekly self-regression-bottleneck fleet-toolchain daily-program-1900"
# shellcheck disable=SC2086
flipped_off() { autos_are "$1" 0 $COORD_ONLY; }
elon() { echo "$W/home-$1/.claude/state/fleet-watch-elon.json"; }
js() { # file, python expression over d
  python3 -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$1" "$2"
}
edit_js() { # file, python statement over d
  python3 -c 'import json, sys
d = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(d, open(sys.argv[1], "w"), indent=2)' "$1" "$2"
}
push_config() { # commit a changed fleet-config.json as coordinator-a
  local sa="$W/home-coordinator-a/agent-state"
  cp "$W/home-coordinator-a/.claude/state/fleet-config.json" "$sa/fleet-config.json"
  git -C "$sa" commit -q --no-verify -am config && git -C "$sa" push -q origin HEAD:main
}
home_sum() { (cd "$W/home-$1" && find . -path ./agent-state/.git -prune -o \( -type f -o -type l \) -print | sort | while read -r f; do echo "$f $(readlink "$f") $(cksum <"$f" 2>/dev/null)"; done | cksum); }
last_part() { sed -n '/^NOT DONE/,$p' "$W/out"; }

group1() {
# 1. full takeover, old host reachable
world
edit_js "$W/home-coordinator-a/.claude/state/fleet-config.json" 'd["issue_scan"]["host_repo_roots"] = {"backup-b": {"owner/dotfiles": "/b/dot"}}; d["worker_placement"]["repos"]["backup-b"] = {"app-id-a": "id:app-id-c", "owner/app": "id:app-id-c"}'
cp "$W/home-coordinator-a/.claude/state/fleet-config.json" "$(elon coordinator-a)"
push_config; clone_for backup-a
printf '{"local_host":"backup-a","runs":[{"id":"run_stale"}]}\n' >"$(elon backup-a)"
r1=$(spawn coordinator-a handoff-runner.sh --loop); r2=$(spawn coordinator-a handoff-runner.sh --loop)
d1=$(spawn coordinator-a handoff-runner.sh --status); d2=$(spawn coordinator-a other.sh handoff-runner.sh --loop)
put_pidfile coordinator-a "$r1"
before=$(ohead)
tk backup-a --yes
DESC="takeover with the old host reachable exits 0"; check test "$rc" -eq 0
DESC="origin now names this host as coordinator"; check test "$(ocoord)" = backup-a
DESC="the old coordinator becomes a backup in this host's slot"
check test "$(oconf | awk '$1 == "backup" { printf "%s ", $2 }')" = "coordinator-a backup-b "
DESC="the fence commit changes only coordinator.conf"
fence=$(git --git-dir="$W/origin.git" log --grep='takes over' -n 1 --format=%H)
check test "$(git --git-dir="$W/origin.git" diff --name-only "$before" "$fence")" = coordinator.conf
DESC="old host sync is stopped over ssh"
check test "$(grep -c com.agent-state.sync "$W/fake/lc-coordinator-a")" -eq 0
DESC="output says old host sync stopped"; check out_has 'old host sync stopped'
DESC="both runners on the old host are gone and reported"
check ok '! alive "$r1" && ! alive "$r2" && out_has "stopped handoff runner pid $r1" && out_has "stopped handoff runner pid $r2"'
DESC="a handoff-runner.sh without --loop and another script that names it survive"; check ok 'alive "$d1" && alive "$d2"'
DESC="the runner pidfile is removed"; check test ! -e "$(runner_pidfile coordinator-a)"
DESC="pkill and killall are never used"; check test ! -e "$W/fake/pkill.log"
DESC="the old host's coordinator automations are off, wrap-up-daily stays on"
check ok 'flipped_off coordinator-a && autos_are coordinator-a 1 wrap-up-daily && out_has "old host automations turned off"'
DESC="fleet-watch and both team audits, disabled while this host was a backup, are on"
check autos_are backup-a 1 fleet-watch team-audit-daily team-audit-weekly
DESC="the installer dry run comes before the install"
check ok 'test "$(grep -n "would update fleet-watch" "$W/out" | head -1 | cut -d: -f1)" -lt "$(grep -n "fleet-watch updated" "$W/out" | head -1 | cut -d: -f1)"'
DESC="nothing is pending and nothing is reported as not done"; check ok 'test ! -e "$(pending_file backup-a)" && ! out_has "NOT DONE"'
DESC="live state is restored from the repo"
check test "$(ls "$W/home-backup-a/live/state" | wc -l | tr -d ' ')" -eq 12 -a -f "$W/home-backup-a/live/mem/m.md"
DESC="the first push passes the shrink guard"; check ok 'test ! -e "$W/home-backup-a/agent-state/.sync-refused" && grep -Eq "pushed|no changes" "$W/out"'
DESC="output shows the push result and the owner steps"; check out_has 'Orca pairing'
DESC=".sync-ok exists"; check test -e "$W/home-backup-a/agent-state/.sync-ok"
DESC="com.elon.fleet-watch.plist is not installed"
check ok 'test -f "$W/home-backup-a/Library/LaunchAgents/com.agent-state.sync.plist" && test ! -e "$W/home-backup-a/Library/LaunchAgents/com.elon.fleet-watch.plist"'
if [ "$(uname -s)" = Darwin ]; then
  la() { ls "$W/home-$1/Library/LaunchAgents" | grep -E 'fleet-health|coordinator-watch' | tr '\n' ' '; }
  DESC="LaunchAgents are switched on both hosts"
  check test "$(la backup-a)|$(la coordinator-a)" = "com.dotfiles.fleet-health-deep.plist com.dotfiles.fleet-health-fast.plist com.dotfiles.fleet-health-medium.plist |com.dotfiles.coordinator-watch.plist "
fi
DESC="fleet-watch-elon.json is complete and local"
check python3 - "$(elon backup-a)" "$W/home-backup-a" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
home = os.path.realpath(sys.argv[2])
dot, app = home + "/GitHub/dotfiles", home + "/projects/app"
run, term = "run_local_backup-a_1", "term_backup-a"
assert d["local_host"] == "backup-a"
assert d["repo_roots"] == [dot, app], d["repo_roots"]
assert d["issue_scan"]["repo_roots"] == {"owner/dotfiles": dot, "owner/app": app}, d["issue_scan"]
assert d["issue_scan"]["host_repo_roots"]["backup-a"] == {"owner/dotfiles": dot, "owner/app": app}
assert d["pr_watch"]["repos"] == ["owner/dotfiles", "owner/app"] and d["pr_watch"]["stuck_minutes"] == 30
assert (d["runs"][0]["id"], d["runs"][0]["terminal"]) == (run, term), d["runs"]
assert d["runs"][0]["waiter_pattern"]
assert (d["issue_scan"]["run"], d["issue_scan"]["from_terminal"]) == (run, term)
assert (d["babysit"]["run"], d["babysit"]["from_terminal"]) == (run, term), d["babysit"]
assert d["babysit"]["per_pass_cap"] == 4 and d["work_order"]["target_workers"] == 18
repos = d["worker_placement"]["repos"]
def ids(dot_id, app_id):
    return {"dot-id-b": "id:" + dot_id, "owner/dotfiles": "id:" + dot_id, "app-id-b": "id:" + app_id, "owner/app": "id:" + app_id}
assert repos["backup-a"] == ids("dot-id-b", "app-id-b"), repos["backup-a"]
assert repos["coordinator-a"] == ids("dot-id-a", "app-id-a"), repos["coordinator-a"]
assert repos["backup-b"]["app-id-b"] == "id:app-id-c" and "app-id-a" not in repos["backup-b"], repos["backup-b"]
PY
DESC="config.json links to it, and the synced fleet-config.json names this host locally and on origin"
check ok 'test "$(readlink "$W/home-backup-a/.config/fleet-watch/config.json")" = "$(elon backup-a)" \
  && test "$(js "$W/home-backup-a/.claude/state/fleet-config.json" "d[\"local_host\"]")" = backup-a \
  && git --git-dir="$W/origin.git" show main:fleet-config.json | grep -q "\"local_host\": \"backup-a\""'

# A plain re-run: no ssh to the old host, no second Orca run, the owner's choices are kept.
: >"$W/fake/ssh.log"
edit_js "$W/fake/orca-backup-a.json" '[a.update(enabled=False) for a in d["automations"] if a["name"] == "team-audit-daily"]'
edit_js "$(elon backup-a)" 'd["work_order"]["max_workers"] = 7'
tk backup-a --yes
DESC="a re-run makes no ssh call"; check ok 'test "$rc" -eq 0 -a ! -s "$W/fake/ssh.log"'
DESC="a re-run keeps the local Orca run"; check test "$(js "$W/fake/orca-backup-a.json" 'd["run_create_count"]')" = 1 -a "$(js "$(elon backup-a)" 'd["runs"][0]["id"]')" = run_local_backup-a_1
DESC="a re-run keeps this host's config and an automation the owner turned off"
check ok 'test "$(js "$(elon backup-a)" "d[\"work_order\"][\"max_workers\"]")" = 7 && autos_are backup-a 0 team-audit-daily'

# --demote-old on a finished takeover: a wrong name is refused, the real one runs step 5 again
before=$(home_sum backup-a)
tk backup-a --yes --demote-old backup-b
DESC="--demote-old with another host is refused and changes nothing"
check ok 'test "$rc" -eq 1 && out_has "the old coordinator is .coordinator-a." && test ! -s "$W/fake/ssh.log" && test "$(home_sum backup-a)" = "$before"'
r3=$(spawn coordinator-a handoff-runner.sh --loop)
tk backup-a --yes --demote-old Coordinator-A
DESC="--demote-old with the real old host demotes it again"; check ok 'test "$rc" -eq 0 && ! alive "$r3" && test ! -e "$(pending_file backup-a)" && out_has "coordinator-a is demoted"'
: >"$W/fake/ssh.log"; tk backup-a --yes
DESC="after --demote-old a plain re-run makes no ssh call"; check test "$rc" -eq 0 -a ! -s "$W/fake/ssh.log"

touch "$W/fake/down-coordinator-a"; tk backup-a --yes --demote-old coordinator-a
DESC="a --demote-old that could not finish prints a re-run with --demote-old"
check ok 'test "$rc" -eq 0 && last_part | grep -q "To finish: bash .*--yes .*--demote-old coordinator-a"'
rm "$W/fake/down-coordinator-a"

# 12. hand back to the old host
tk coordinator-a --yes
DESC="hand back from B to A with the same command works"; check test "$rc" -eq 0 -a "$(ocoord)" = coordinator-a
DESC="hand back turns the automations round again"; check ok 'flipped_off backup-a && autos_are coordinator-a 1 fleet-watch team-audit-daily team-audit-weekly'
DESC="hand back reuses the run that lives on A"; check test "$(js "$(elon coordinator-a)" 'd["issue_scan"]["run"]')" = run_coord_a_1
DESC="after hand back the other host is a backup again"; check test "$(oconf | grep -c '^backup backup-a$')" -eq 1
sync_as backup-a push
DESC="after hand back the previous coordinator's push is refused"; check test "$rc" -eq 1 -a "$(grep -c 'coordinator refused: this host is not coordinator-a' "$W/sout")" -eq 1
}

group2() {
# 2 and 3. old host off, then it returns
world; clone_for backup-a; touch "$W/fake/down-coordinator-a"
r1=$(spawn coordinator-a handoff-runner.sh --loop); put_pidfile coordinator-a "$r1"
tk backup-a --yes
DESC="takeover with the old host unreachable passes"; check test "$rc" -eq 0 -a "$(ocoord)" = backup-a
DESC="output says fenced by coordinator.conf"; check out_has 'old host unreachable, fenced by coordinator.conf'
DESC="the final summary names every skipped step and the command to finish"
check ok 'last_part | grep -q "sync and handoff runner were not stopped and its automations were not turned off" && last_part | grep -q "To finish: bash .*--yes"'
DESC="the old host's name is kept as pending"; check test "$(pending backup-a)" = coordinator-a
tk backup-a --yes
DESC="a re-run while it is still off keeps it pending"; check test "$rc" -eq 0 -a "$(pending backup-a)" = coordinator-a
rm "$W/fake/down-coordinator-a"
echo newer >"$W/home-coordinator-a/live/mem/new.md"
before=$(ohead); live_before=$(cd "$W/home-coordinator-a/live" && find . -type f | sort | xargs cat | shasum)
sync_as coordinator-a push
DESC="the returning old host's push is refused"; check test "$rc" -eq 1 -a "$(grep -c '^coordinator refused: this host is not backup-a$' "$W/sout")" -eq 1
DESC="origin is unchanged by the returning host"; check test "$(ohead)" = "$before"
DESC="the returning host's live files are intact"
check test "$(cd "$W/home-coordinator-a/live" && find . -type f | sort | xargs cat | shasum)" = "$live_before" -a -f "$W/home-coordinator-a/live/mem/new.md"
DESC="the returning host's repo is untouched"; check test -z "$(git -C "$W/home-coordinator-a/agent-state" status --porcelain)"
tk backup-a --yes --dry-run
DESC="a dry run reports the open step and changes nothing on the old host"
check ok 'test "$rc" -eq 0 && alive "$r1" && test "$(pending backup-a)" = coordinator-a && out_has "would stop handoff runner pid(s): $r1" && autos_are coordinator-a 1 fleet-watch'
tk backup-a --yes
DESC="a re-run after the old host returned finishes the demotion"
check ok 'test "$rc" -eq 0 && ! alive "$r1" && flipped_off coordinator-a && test ! -e "$(pending_file backup-a)" && ! grep -q com.agent-state.sync "$W/fake/lc-coordinator-a"'

# 4. not a backup
world; mkdir -p "$W/home-stranger"; ln -s "$W/home-backup-a/GitHub/dotfiles" "$W/home-stranger/dotfiles"; git clone -q -b main "$W/origin.git" "$W/home-stranger/agent-state"
before=$(ohead); tk stranger --yes
DESC="a host without a backup line is refused"; check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "not a backup"'
}

group3() {
# 5. missing --yes, dry run, --demote-old mismatch before a takeover
world; clone_for backup-a; before=$(ohead); tk backup-a
DESC="missing --yes refuses after printing the plan"; check test "$rc" -eq 1 -a "$(ohead)" = "$before"
DESC="the plan is printed"; check out_has 'fence'
r1=$(spawn coordinator-a handoff-runner.sh --loop)
sum="$(home_sum backup-a) $(home_sum coordinator-a) $(cat "$W"/fake/lc-* "$W"/fake/orca-*.json | cksum)"
tk backup-a --dry-run
DESC="--dry-run exits 0 and changes no file, automation, LaunchAgent or process on either host"
check ok 'test "$rc" -eq 0 -a "$(ohead)" = "$before" && alive "$r1" && test "$(home_sum backup-a) $(home_sum coordinator-a) $(cat "$W"/fake/lc-* "$W"/fake/orca-*.json | cksum)" = "$sum"'
DESC="--dry-run shows the flip on both hosts, the runner, the config and the run"
check ok 'test "$(grep -c "would update fleet-watch" "$W/out")" -eq 2 && out_has "would stop handoff runner pid(s): $r1" && out_has "would write .*fleet-watch-elon.json" && out_has "would create a local Orca run"'
tk backup-a --yes --demote-old backup-b
DESC="--demote-old with another host is refused before the fence"; check test "$rc" -eq 1 -a "$(ohead)" = "$before" -a ! -e "$(pending_file backup-a)"

# 6. earlier backup reachable
world; clone_for backup-b; before=$(ohead); tk backup-b --yes
DESC="an earlier backup that answers ssh blocks the takeover"; check test "$rc" -eq 1 -a "$(ohead)" = "$before"
DESC="the warning names the earlier backup and --skip-order"; check ok 'out_has backup-a && out_has --skip-order'
tk backup-b --yes --skip-order
DESC="--skip-order lets it continue"; check test "$rc" -eq 0 -a "$(ocoord)" = backup-b
world; clone_for backup-b; touch "$W/fake/down-backup-a"; tk backup-b --yes
DESC="an earlier backup that is off does not block"; check test "$rc" -eq 0 -a "$(ocoord)" = backup-b
}

group4() {
# 7. rejected push retries once
world; clone_for backup-a
printf '#!/bin/sh\n[ -e "%s/rejected" ] && exit 0\ntouch "%s/rejected"\necho "rejected once" >&2\nexit 1\n' "$W" "$W" >"$W/origin.git/hooks/pre-receive"
chmod +x "$W/origin.git/hooks/pre-receive"
tk backup-a --yes
DESC="a rejected fence push is retried once and succeeds"; check ok 'test "$rc" -eq 0 -a "$(ocoord)" = backup-a && out_has "retry"'
DESC="the retry leaves one fence commit"; check test "$(git --git-dir="$W/origin.git" log --oneline | grep -c 'takes over')" -eq 1
world; clone_for backup-a
printf '#!/bin/sh\nmv "%s/origin.git/HEAD" "%s/HEAD.off"\nexit 1\n' "$W" "$W" >"$W/origin.git/hooks/pre-receive"; chmod +x "$W/origin.git/hooks/pre-receive"
tk backup-a --yes; frc=$rc
DESC="origin lost during the fence push stops at step 4 and leaves no local commit"
check ok 'test "$frc" -eq 1 && out_has "git fetch failed during the retry" && test "$(git -C "$W/home-backup-a/agent-state" rev-parse HEAD)" = "$(git -C "$W/home-backup-a/agent-state" rev-parse origin/main)"'
mv "$W/HEAD.off" "$W/origin.git/HEAD"; rm "$W/origin.git/hooks/pre-receive"
tk backup-a --yes
DESC="the printed re-run passes once origin is back"; check test "$rc" -eq 0 -a "$(ocoord)" = backup-a
world; clone_for backup-a
printf '#!/bin/sh\necho "always rejected" >&2\nexit 1\n' >"$W/origin.git/hooks/pre-receive"; chmod +x "$W/origin.git/hooks/pre-receive"
before=$(ohead); tk backup-a --yes
DESC="a second rejection stops with the state and next command"; check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "Next"'
DESC="a fence that never landed leaves nothing pending and no local commit"
check ok 'test ! -e "$(pending_file backup-a)" && test -z "$(git -C "$W/home-backup-a/agent-state" log --oneline origin/main..HEAD)"'
}

group5() {
# 8. the old host's sync stays loaded: the runner and the flip still happen, then exit 5
world; clone_for backup-a; touch "$W/fake/stuck"
r1=$(spawn coordinator-a handoff-runner.sh --loop); put_pidfile coordinator-a "$r1"
tk backup-a --yes
DESC="old host sync still loaded stops at step 5 with exit 5"; check ok 'test "$rc" -eq 5 -a "$(ocoord)" = backup-a && out_has "step 5" && out_has "Next"'
DESC="the runner is stopped although the sync stayed loaded"; check ok '! alive "$r1" && test ! -e "$(runner_pidfile coordinator-a)"'
DESC="the automations are off although the sync stayed loaded"; check ok 'flipped_off coordinator-a && grep -q com.agent-state.sync "$W/fake/lc-coordinator-a"'
DESC="the takeover stays pending and the summary says the sync is loaded"; check ok 'test "$(pending backup-a)" = coordinator-a && last_part | grep -q "sync is still loaded on coordinator-a"'
after_fence=$(ohead); rm "$W/fake/stuck"
tk backup-a --yes
DESC="rerun says this host is already the coordinator and finishes"; check ok 'test "$rc" -eq 0 && out_has "already the coordinator"'
DESC="rerun stops the sync and clears the pending name"; check ok '! grep -q com.agent-state.sync "$W/fake/lc-coordinator-a" && test ! -e "$(pending_file backup-a)"'
DESC="rerun adds no commit before the sync push"; check test "$(git --git-dir="$W/origin.git" log --oneline "$after_fence"..main | grep -vc 'sync backup-a')" -eq 0
DESC="rerun restored live state"; check test "$(ls "$W/home-backup-a/live/state" | wc -l | tr -d ' ')" -eq 12
: >"$W/fake/ssh.log"; tk backup-a --yes
DESC="a third run is safe and makes no ssh call"; check test "$rc" -eq 0 -a ! -s "$W/fake/ssh.log"

# 9. own .zshenv.local kept
world; clone_for backup-a; echo B-own >"$W/home-backup-a/.zshenv.local"
tk backup-a --yes
DESC=".zshenv.local on this host is kept"; check test "$(cat "$W/home-backup-a/.zshenv.local")" = B-own
world; clone_for backup-a; tk backup-a --yes
DESC="without an own .zshenv.local the restored one stays"; check test "$(cat "$W/home-backup-a/.zshenv.local")" = A-own

# 10. which LaunchAgents are loaded here
world; clone_for backup-a; : >"$W/fake/launchctl.log"; SKIP=0 tk backup-a --yes
DESC="of the agent-state plists only the sync one is loaded"
check ok 'grep -q " bootstrap .*com.agent-state.sync.plist" "$W/fake/launchctl.log" && ! grep -q "com.elon" "$W/fake/launchctl.log"'
DESC="only the fake launchctl ran (state files are in the fixture)"; check test "$(grep -c '^launchctl lc-' "$W/fake/launchctl.log")" -eq "$(wc -l <"$W/fake/launchctl.log" | tr -d ' ')"
}

group6() {
# 11. zsh as the old host's login shell: it does not split an unquoted "$pids"
if command -v zsh >/dev/null 2>&1; then
  world; clone_for backup-a
  r1=$(spawn coordinator-a handoff-runner.sh --loop); r2=$(spawn coordinator-a handoff-runner.sh --loop)
  d1=$(spawn coordinator-a handoff-runner.sh --status); put_pidfile coordinator-a "$r2"
  SSH_SHELL=zsh tk backup-a --yes
  DESC="with zsh over ssh both runners stop, the decoy survives, the pidfile goes"
  check ok 'test "$rc" -eq 0 && ! alive "$r1" && ! alive "$r2" && alive "$d1" && test ! -e "$(runner_pidfile coordinator-a)"'
  DESC="with zsh over ssh the automations are off and nothing is pending"; check ok 'flipped_off coordinator-a && test ! -e "$(pending_file backup-a)"'
else
  echo "SKIP: zsh not installed, zsh runner-stop case not run"
fi
}

group7() {
# 13. a runner that does not stop
world; clone_for backup-a
r1=$(spawn coordinator-a handoff-runner.sh --loop); r2=$(IGNORE_TERM=1 spawn coordinator-a handoff-runner.sh --loop); put_pidfile coordinator-a "$r2"
until [ -e "$W/home-coordinator-a/run/handoff-runner.sh.ready" ]; do sleep 0.1; done # its trap is set
TAKEOVER_RUNNER_WAIT=4 tk backup-a --yes
DESC="a runner that ignores TERM is reported as running, never as stopped"
check ok 'alive "$r2" && ! alive "$r1" && out_has "WARNING: handoff runner pid $r2 is still running" && ! out_has "stopped handoff runner pid $r2"'
DESC="its pidfile and the pending name stay, the flip still ran"
check ok 'test "$rc" -eq 0 && test -e "$(runner_pidfile coordinator-a)" && test "$(pending backup-a)" = coordinator-a && flipped_off coordinator-a && last_part | grep -q "not confirmed stopped"'
kill -KILL "$r2"
tk backup-a --yes
DESC="once it is gone a re-run finishes"; check ok 'test "$rc" -eq 0 && test ! -e "$(pending_file backup-a)" && test ! -e "$(runner_pidfile coordinator-a)"'

# 14. no Orca on the old host
world; clone_for backup-a
SSH_ORCA_CLI="$W/no-orca" tk backup-a --yes
DESC="without Orca on the old host nothing claims its automations are off"
check ok 'test "$rc" -eq 0 && ! out_has "old host automations turned off" && ! out_has "is demoted" && last_part | grep -q "Orca is not installed on coordinator-a"'
DESC="without Orca on the old host the takeover stays pending"; check test "$(pending backup-a)" = coordinator-a
tk backup-a --yes
DESC="a re-run with Orca back finishes"; check ok 'test "$rc" -eq 0 && flipped_off coordinator-a && test ! -e "$(pending_file backup-a)"'

# 14b. self-regression-bottleneck stays enabled on the old host after install
world; clone_for backup-a
edit_js "$W/fake/orca-coordinator-a.json" 'd["stuck_enabled"] = ["self-regression-bottleneck"]'
tk backup-a --yes
DESC="a bottleneck job still on at the old host is reported and does not mark the host clean"
check ok 'test "$rc" -eq 0 && out_has "not shown as disabled after the install: self-regression-bottleneck" && ! out_has "old host automations turned off" && ! out_has "is demoted" && test "$(pending backup-a)" = coordinator-a && last_part | grep -q "not shown as disabled after the install: self-regression-bottleneck"'
edit_js "$W/fake/orca-coordinator-a.json" 'd["stuck_enabled"] = []'
tk backup-a --yes
DESC="once the bottleneck job turns off a re-run finishes demotion"
check ok 'test "$rc" -eq 0 && flipped_off coordinator-a && test ! -e "$(pending_file backup-a)" && out_has "coordinator-a is demoted"'

# 15. a later stop still prints what step 5 left open
world; clone_for backup-a; touch "$W/fake/down-coordinator-a"
printf '#!/bin/sh\n[ -e "%s/fenced" ] && exit 1\ntouch "%s/fenced"\n' "$W" "$W" >"$W/origin.git/hooks/pre-receive"; chmod +x "$W/origin.git/hooks/pre-receive"
tk backup-a --yes
DESC="a stop at step 9 still lists the old host's open steps"; check ok 'test "$rc" -eq 1 && out_has "STOPPED at step 9" && last_part | grep -q "coordinator-a did not answer ssh"'
}

group8() {
# 16. invalid local or synced files stop before anything changes
for bad in .claude/state/fleet-watch-elon.json .claude/state/fleet-config.json .config/fleet-watch/config.json; do
  world; clone_for backup-a; mkdir -p "$(dirname "$W/home-backup-a/$bad")"; echo '{"runs": [' >"$W/home-backup-a/$bad"
  before=$(ohead) sum=$(home_sum backup-a); tk backup-a --yes
  DESC="invalid $bad stops before the fence and nothing changes"
  check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "$bad" && test "$(home_sum backup-a)" = "$sum" && test ! -e "$W/fake/ssh.log"'
done
bad_conf() { # what, shell command run in coordinator-a's checkout
  world; (cd "$W/home-coordinator-a/agent-state" && eval "$2" && git add -A && git commit -q --no-verify -m conf && git push -q origin HEAD:main)
  clone_for backup-a; before=$(ohead) sum=$(home_sum backup-a); tk backup-a --yes
  DESC="$1 stops non zero and nothing changes"
  check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "missing or invalid" && test "$(home_sum backup-a)" = "$sum" && test ! -e "$W/fake/ssh.log"'
}
bad_conf "a missing coordinator.conf" 'git rm -q coordinator.conf'
bad_conf "a coordinator.conf without a coordinator" 'sed -i.bak /^coordinator/d coordinator.conf && rm coordinator.conf.bak'
bad_conf "a coordinator.conf with two coordinators" 'echo "coordinator backup-b" >>coordinator.conf'
bad_conf "a host name that ssh would read as an option" 'echo "backup -oProxyCommand=x" >>coordinator.conf'
}

group9() {
# 17. no Orca here: local state is still valid, and a re-run with Orca finishes
world; clone_for backup-a
TK_ORCA_CLI="$W/no-orca" tk backup-a --yes
DESC="without Orca here the takeover completes and says what is not done"
check ok 'test "$rc" -eq 0 -a "$(ocoord)" = backup-a && last_part | grep -q "no local Orca run was made" && last_part | grep -q "Orca automations were not turned on" && test "$(js "$(elon backup-a)" "d[\"local_host\"]")" = backup-a'
echo local-edit >"$W/home-backup-a/live/mem/m.md"
tk backup-a --yes
DESC="a re-run with Orca makes the run, turns on the automations and keeps newer live files"
check ok 'test "$rc" -eq 0 && autos_are backup-a 1 fleet-watch team-audit-daily team-audit-weekly && test "$(js "$(elon backup-a)" "d[\"issue_scan\"][\"run\"]")" = run_local_backup-a_1 && test "$(cat "$W/home-backup-a/live/mem/m.md")" = local-edit'

# 18. unset babysit fields stay unset, and a mirror of the old host's run is not taken as local
world
edit_js "$W/home-coordinator-a/.claude/state/fleet-config.json" 'd["babysit"] = {"per_pass_cap": 4}'
push_config; clone_for backup-a
edit_js "$W/fake/orca-backup-a.json" 'd["runs"]["run_coord_a_1"] = {"id": "run_coord_a_1", "coordinator_handle": "peer:peerconv_1"}'
tk backup-a --yes
DESC="unset babysit fields stay unset"; check test "$(js "$(elon backup-a)" 'd["babysit"]')" = "{'per_pass_cap': 4}"
DESC="a run mirrored from another host is replaced by a local one"; check test "$(js "$(elon backup-a)" 'd["runs"][0]["id"]')" = run_local_backup-a_1

# a run whose home host is off is not local either
world; clone_for backup-a; touch "$W/fake/down-coordinator-a"
edit_js "$W/fake/orca-backup-a.json" 'd["runs"]["run_coord_a_1"] = {"error": "run_home_unreachable"}'
tk backup-a --yes
DESC="a run whose home host is unreachable is replaced by a local one"
check ok 'test "$rc" -eq 0 && test "$(js "$(elon backup-a)" "[d[\"runs\"][0][\"id\"], d[\"issue_scan\"][\"run\"], d[\"babysit\"][\"run\"]]")" = "$(python3 -c "print([\"run_local_backup-a_1\"] * 3)")"'

# unpushed commits or a dirty tree stop the takeover before the fence
world; clone_for backup-a
git -C "$W/home-backup-a/agent-state" commit -q --allow-empty --no-verify -m local-only
before=$(ohead); tk backup-a --yes
DESC="unpushed local commits refuse and are printed"; check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "local-only"'
world; clone_for backup-a; echo x >"$W/home-backup-a/agent-state/stray.txt"
before=$(ohead); tk backup-a --yes
DESC="a dirty tree refuses and is printed"; check ok 'test "$rc" -eq 1 -a "$(ohead)" = "$before" && out_has "stray.txt"'
}

# The groups share nothing but $base, so they run side by side.
for g in 1 2 3 4 5 6 7 8 9; do "group$g" >"$base/group$g.out" 2>&1 & done
wait
cat "$base"/group?.out
pass=$(cat "$base"/group?.out | grep -c '^ok ')
fail=$(cat "$base"/group?.out | grep -c '^FAIL ')
for g in 1 2 3 4 5 6 7 8 9; do grep -qE '^(ok |SKIP)' "$base/group$g.out" || { echo "FAIL group $g ran no check"; fail=$((fail + 1)); }; done
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
