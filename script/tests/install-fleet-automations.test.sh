#!/usr/bin/env bash
# shellcheck disable=SC2015
# Tests for install-fleet-automations.sh with a fake orca CLI (never touches live automations).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
script="$root/script/install-fleet-automations.sh"
_real_home=${DOTFILES_REAL_HOME:-${TEST_REAL_HOME:-}}
if [ -z "$_real_home" ]; then
  _real_home=$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
fi
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091,SC2015
. "$here/lib/asdf-pin.sh"
_asdf_data=${ASDF_DATA_DIR:-$_real_home/.asdf}
_py_ver=${ASDF_PYTHON_VERSION:-$(awk '$1 == "python" { print $2; exit }' "$root/.tool-versions")}
python3_bin="$_asdf_data/installs/python/$_py_ver/bin/python3"
[ -x "$python3_bin" ] || python3_bin=$(ASDF_DATA_DIR="$_asdf_data" asdf which python3 2>/dev/null || true)
[ -x "$python3_bin" ] || python3_bin=$(command -v python3 2>/dev/null || true)
[ -x "$python3_bin" ] || { echo "FAIL: no python3 for fake orca tests" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
export ASDF_DATA_DIR="$_asdf_data"
mkdir -p "$HOME/.config/fleet-watch" "$HOME/agent-state" "$tmp/bin"
export PATH="$tmp/bin:$PATH"
export ORCA_CLI_COMMAND="$tmp/bin/orca"
export FLEET_AUTOMATIONS_ENV="$HOME/.config/fleet-watch/automations.env"
export DOTFILES_DIR="$root"
export FLEET_WATCH_CONFIG="$HOME/config/fleet-watch.json"
export FLEET_WATCH_STATE="$HOME/state/fleet-watch.state.json"
export FLEET_WATCH_PRECHECK_LOG="$HOME/logs/fleet-watch-precheck.log"
printf '%s\n' \
  "DOTFILES_DIR=$DOTFILES_DIR" \
  "FLEET_WATCH_CONFIG=$FLEET_WATCH_CONFIG" \
  "FLEET_WATCH_STATE=$FLEET_WATCH_STATE" \
  "FLEET_WATCH_PRECHECK_LOG=$FLEET_WATCH_PRECHECK_LOG" \
  >"$FLEET_AUTOMATIONS_ENV"

cat >"$tmp/bin/hostname" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_HOSTNAME:-throwaway}"
EOS
chmod +x "$tmp/bin/hostname"

FAKE_ORCA_PY="$root/script/tests/lib/fake-orca-automations.py"
export FAKE_ORCA_PY
export FAKE_ORCA_STORE="$tmp/orca-automations.json"

cat >"$tmp/bin/orca" <<EOS
#!/usr/bin/env bash
export ASDF_DATA_DIR="$_asdf_data"
export ASDF_PYTHON_VERSION="\${ASDF_PYTHON_VERSION:-}"
exec "$python3_bin" "$FAKE_ORCA_PY" "\$@"
EOS
chmod +x "$tmp/bin/orca"

cat >"$tmp/bin/launchctl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tmp/launchctl.log"
exit 0
EOS
chmod +x "$tmp/bin/launchctl"
export FLEET_AUTOMATIONS_LAUNCHCTL="$tmp/bin/launchctl"

pass=0
fail=0
check() {
  local desc=$1
  shift
  if "$@"; then
    pass=$((pass + 1))
    echo "ok   $desc"
  else
    fail=$((fail + 1))
    echo "FAIL $desc"
  fi
}

shellcheck -x --severity=error "$script"

export FAKE_HOSTNAME=throwaway
bad_opt_rc=0
bash "$script" --bogus >/dev/null 2>&1 || bad_opt_rc=$?
check 'unknown option exits 2' test "$bad_opt_rc" -eq 2
bad_dry_rc=0
bash "$script" --dry-run >/dev/null 2>&1 || bad_dry_rc=$?
check '--dry-run without --install exits 2' test "$bad_dry_rc" -eq 2
missing_coord_rc=0
missing_coord_out=$(bash "$script" --install 2>&1) || missing_coord_rc=$?
check 'missing coordinator.conf exits non-zero' test "$missing_coord_rc" -ne 0
echo "$missing_coord_out" | grep -q 'coordinator.conf' && check 'missing coordinator.conf names coordinator.conf' true || check 'missing coordinator.conf names coordinator.conf' false
printf 'backup some-host\n' >"$HOME/agent-state/coordinator.conf"
empty_coord_rc=0
empty_coord_out=$(bash "$script" --install 2>&1) || empty_coord_rc=$?
check 'coordinator.conf without coordinator entry exits non-zero' test "$empty_coord_rc" -ne 0
echo "$empty_coord_out" | grep -q 'missing coordinator' && check 'coordinator.conf without coordinator entry reports reason' true || check 'coordinator.conf without coordinator entry reports reason' false
rm -f "$HOME/agent-state/coordinator.conf"

printf 'coordinator coord-host\n' >"$HOME/agent-state/coordinator.conf"

dry=$(bash "$script" --dry-run --install 2>&1)
over=$(echo "$dry" | grep -oE -- '--precheck-timeout [0-9]+' | awk '$2 > 600' | head -1)
[ -z "$over" ] && check 'every precheck timeout fits the Orca 600s cap' true || check "every precheck timeout fits the Orca 600s cap ($over)" false
echo "$dry" | grep -q '\[dry-run\]' && echo "$dry" | grep -q 'fleet-watch' && check 'dry-run prints fleet-watch create' true || check 'dry-run prints fleet-watch create' false
echo "$dry" | grep -q 'wrap-up-scheduled' && check 'dry-run installs no 10 minute wrap-up-scheduled round' false || check 'dry-run installs no 10 minute wrap-up-scheduled round' true
echo "$dry" | grep -q 'wrap-up-daily' && echo "$dry" | grep -q '0 10,22 \* \* \*' && check 'dry-run prints wrap-up-daily create at 10:00 and 22:00' true || check 'dry-run prints wrap-up-daily create at 10:00 and 22:00' false
echo "$dry" | grep -q 'wrap-up.sh --daily' && check 'dry-run wrap-up-daily runs wrap-up.sh --daily' true || check 'dry-run wrap-up-daily runs wrap-up.sh --daily' false
echo "$dry" | grep -q 'sync-team-skills-drift' && check 'dry-run prints sync drift create' true || check 'dry-run prints sync drift create' false
echo "$dry" | grep -q 'team-audit-daily' && echo "$dry" | grep -q '30 6 \* \* \*' && check 'dry-run prints team-audit-daily create at 06:30' true || check 'dry-run prints team-audit-daily create at 06:30' false
echo "$dry" | grep -q 'automation-precheck-team-audit-daily.sh' && check 'dry-run team-audit-daily runs daily precheck script' true || check 'dry-run team-audit-daily runs daily precheck script' false
echo "$dry" | grep -q 'team-audit-weekly' && check 'dry-run prints team audit create' true || check 'dry-run prints team audit create' false
sr_dry_line=$(printf '%s\n' "$dry" | grep -F 'automations create' | grep -F -- '--name self-regression-bottleneck' | head -n 1 || true)
echo "$dry" | grep -q 'would create self-regression-bottleneck (0 \*/2 \* \* \*)' && check 'dry-run prints self-regression-bottleneck create every 2 hours' true || check 'dry-run prints self-regression-bottleneck create every 2 hours' false
echo "$sr_dry_line" | grep -q 'self-regression-daily-brief.py' && echo "$sr_dry_line" | grep -q -- '--bottleneck-check' && echo "$sr_dry_line" | grep -q '</dev/null' && check 'dry-run self-regression-bottleneck runs self-regression-daily-brief.py --bottleneck-check </dev/null' true || check 'dry-run self-regression-bottleneck runs self-regression-daily-brief.py --bottleneck-check </dev/null' false
echo "$dry" | grep -q 'weekly-update' && check 'dry-run prints weekly-update create' true || check 'dry-run prints weekly-update create' false
echo "$dry" | grep -q 'fleet-toolchain' && check 'dry-run prints fleet-toolchain create' true || check 'dry-run prints fleet-toolchain create' false
echo "$dry" | grep -q 'daily-program-1900' && check 'dry-run prints daily-program-1900 create' true || check 'dry-run prints daily-program-1900 create' false
echo "$dry" | grep -q 'staging-daily-1900' && check 'dry-run prints no staging-daily-1900' false || check 'dry-run prints no staging-daily-1900' true
echo "$dry" | grep -q '0 19 \* \* \*' && check 'dry-run includes 0 19 * * * schedule for daily-program-1900' true || check 'dry-run includes 0 19 * * * schedule for daily-program-1900' false
echo "$dry" | grep -q 'Asia/Taipei' && check 'dry-run includes Asia/Taipei timezone for daily-program-1900' true || check 'dry-run includes Asia/Taipei timezone for daily-program-1900' false
echo "$dry" | grep -q 'would create' && check 'dry-run labels would-create' true || check 'dry-run labels would-create' false
[ ! -f "$FAKE_ORCA_STORE" ] && check 'dry-run leaves store absent' true || check 'dry-run leaves store absent' false

first=$(bash "$script" --install 2>&1)
echo "$first" | grep -q 'fleet-watch created' && check 'first install creates fleet-watch' true || check 'first install creates fleet-watch' false
echo "$first" | grep -q 'wrap-up-scheduled' && check 'first install creates no wrap-up-scheduled' false || check 'first install creates no wrap-up-scheduled' true
echo "$first" | grep -q 'wrap-up-daily created' && check 'first install creates wrap-up-daily' true || check 'first install creates wrap-up-daily' false
echo "$first" | grep -q 'sync-team-skills-drift created' && check 'first install creates sync drift' true || check 'first install creates sync drift' false
echo "$first" | grep -q 'team-audit-daily created' && check 'first install creates team audit daily' true || check 'first install creates team audit daily' false
echo "$first" | grep -q 'team-audit-weekly created' && check 'first install creates team audit weekly' true || check 'first install creates team audit weekly' false
echo "$first" | grep -q 'self-regression-bottleneck created' && check 'first install creates self-regression-bottleneck' true || check 'first install creates self-regression-bottleneck' false
echo "$first" | grep -q 'weekly-update created' && check 'first install creates weekly-update' true || check 'first install creates weekly-update' false
echo "$first" | grep -q 'fleet-toolchain created' && check 'first install creates fleet-toolchain' true || check 'first install creates fleet-toolchain' false
echo "$first" | grep -q 'daily-program-1900 created' && check 'first install creates daily-program-1900' true || check 'first install creates daily-program-1900' false

status_off=$(bash "$script" --status)
echo "$status_off" | grep -q 'fleet-watch: disabled' && check 'non-coordinator status disabled fleet-watch' true || check 'non-coordinator status disabled fleet-watch' false
echo "$status_off" | grep -q 'wrap-up-scheduled' && check 'status lists no wrap-up-scheduled' false || check 'status lists no wrap-up-scheduled' true
echo "$status_off" | grep -q 'wrap-up-daily: enabled' && check 'non-coordinator status enabled wrap-up-daily' true || check 'non-coordinator status enabled wrap-up-daily' false
echo "$status_off" | grep -q 'team-audit-daily: disabled' && check 'non-coordinator status disabled team-audit-daily' true || check 'non-coordinator status disabled team-audit-daily' false
echo "$status_off" | grep -q 'team-audit-weekly: disabled' && check 'non-coordinator status disabled team-audit-weekly' true || check 'non-coordinator status disabled team-audit-weekly' false
echo "$status_off" | grep -q 'self-regression-bottleneck: disabled' && check 'non-coordinator status disabled self-regression-bottleneck' true || check 'non-coordinator status disabled self-regression-bottleneck' false
echo "$status_off" | grep -q 'daily-program-1900: disabled' && check 'non-coordinator status disabled daily-program-1900' true || check 'non-coordinator status disabled daily-program-1900' false

# Re-running the installer on a non-coordinator host fixes a stale rrule (0 */2 * * *) and a disabled entry.
python3 - <<'PY'
import json, os
p = os.environ["FAKE_ORCA_STORE"]
d = json.load(open(p))
for a in d["automations"]:
    if a["name"] == "wrap-up-daily":
        a["rrule"] = "0 */2 * * *"
        a["enabled"] = False
json.dump(d, open(p, "w"))
PY
fix_stale=$(bash "$script" --install 2>&1)
echo "$fix_stale" | grep -q 'wrap-up-daily updated' && check 're-run updates stale disabled wrap-up-daily' true || check 're-run updates stale disabled wrap-up-daily' false
stale_fixed_ok=0
if python3 - <<'PY'
import json, os, sys
d = json.load(open(os.environ["FAKE_ORCA_STORE"]))
by_name = {a["name"]: a for a in d["automations"]}
w = by_name["wrap-up-daily"]
f = by_name["fleet-watch"]
if w.get("rrule") != "0 10,22 * * *" or not w.get("enabled") or f.get("enabled"):
    sys.exit(1)
PY
then
  stale_fixed_ok=1
fi
check 're-run fixes stale 0 */2 * * * rrule and enables wrap-up-daily while keeping fleet-watch disabled' test "$stale_fixed_ok" -eq 1
echo "$status_off" | grep -q 'fleet-toolchain: disabled' && check 'non-coordinator status disabled fleet-toolchain' true || check 'non-coordinator status disabled fleet-toolchain' false

# A host that still has the old 10 minute wrap-up-scheduled entry loses it on re-install (owner decision 2026-11-23, #1533).
python3 - <<'PY'
import json, os
p = os.environ["FAKE_ORCA_STORE"]
d = json.load(open(p))
old = dict(next(a for a in d["automations"] if a["name"] == "wrap-up-daily"))
old["id"] = "auto_legacy_wrap_10"
old["name"] = "wrap-up-scheduled"
old["rrule"] = "*/10 * * * *"
d["automations"].append(old)
json.dump(d, open(p, "w"))
PY
legacy_wrap=$(bash "$script" --install 2>&1)
echo "$legacy_wrap" | grep -q 'wrap-up-scheduled removed' && check 're-install removes the legacy 10 minute wrap-up-scheduled' true || check 're-install removes the legacy 10 minute wrap-up-scheduled' false
bash "$script" --status | grep -q 'wrap-up-scheduled' && check 'status lists no wrap-up-scheduled after removal' false || check 'status lists no wrap-up-scheduled after removal' true
echo "$legacy_wrap" | grep -q 'wrap-up-daily unchanged' && check 'legacy removal leaves wrap-up-daily untouched' true || check 'legacy removal leaves wrap-up-daily untouched' false

# A host that still has the old staging-daily-1900 entry loses it on re-install (#834).
python3 - <<'PY'
import json, os
p = os.environ["FAKE_ORCA_STORE"]
d = json.load(open(p))
old = dict(next(a for a in d["automations"] if a["name"] == "daily-program-1900"))
old["id"] = "auto_legacy_staging"
old["name"] = "staging-daily-1900"
d["automations"].append(old)
json.dump(d, open(p, "w"))
PY
legacy=$(bash "$script" --install 2>&1)
echo "$legacy" | grep -q 'staging-daily-1900 removed' && check 're-install removes legacy staging-daily-1900' true || check 're-install removes legacy staging-daily-1900' false

ids=$(python3 -c 'import json, os; d=json.load(open(os.environ["FAKE_ORCA_STORE"])); print(" ".join(a["id"] for a in d["automations"]))')

second=$(bash "$script" --install 2>&1)
echo "$second" | grep -q 'unchanged' && check 'second install reports unchanged' true || check 'second install reports unchanged' false
ids2=$(python3 -c 'import json, os; d=json.load(open(os.environ["FAKE_ORCA_STORE"])); print(" ".join(a["id"] for a in d["automations"]))')
[ "$ids" = "$ids2" ] && check 'second install keeps automation ids' true || check 'second install keeps automation ids' false

export FAKE_HOSTNAME=coord-host
coord=$(bash "$script" --install 2>&1)
python3 - <<'PY' && check 'coordinator runs board-sweep hourly' true || check 'coordinator runs board-sweep hourly' false
import json, os, sys
row = next(a for a in json.load(open(os.environ["FAKE_ORCA_STORE"]))["automations"] if a["name"] == "board-sweep")
sys.exit(0 if row["rrule"] == "20 * * * *" and row["enabled"] and "script/board-sweep.py" in row["precheck"]["command"] and "ORCA_CLI_COMMAND=" in row["precheck"]["command"] else 1)
PY
echo "$coord" | grep -q 'updated\|unchanged' && check 'coordinator install settles' true || check 'coordinator install settles' false
coord_status=$(bash "$script" --status)
# fleet-watch already exists (disabled), so the coordinator keeps that state: the owner flips it, not the installer (#1838).
echo "$coord_status" | grep -q 'fleet-watch: disabled' && check 'coordinator keeps an existing disabled fleet-watch' true || check 'coordinator keeps an existing disabled fleet-watch' false
echo "$coord_status" | grep -q 'wrap-up-daily: enabled' && check 'coordinator status enabled wrap-up-daily' true || check 'coordinator status enabled wrap-up-daily' false
echo "$coord_status" | grep -q 'fleet-toolchain: enabled' && check 'coordinator status enabled fleet-toolchain' true || check 'coordinator status enabled fleet-toolchain' false
echo "$coord_status" | grep -q 'daily-program-1900: enabled' && check 'coordinator status enabled daily-program-1900' true || check 'coordinator status enabled daily-program-1900' false
echo "$coord_status" | grep -q 'sync-team-skills-drift: disabled' && check 'coordinator creates sync-team-skills-drift disabled (owner opt-in)' true || check 'coordinator creates sync-team-skills-drift disabled (owner opt-in)' false
# Both team-audit jobs already exist disabled from the non-coordinator run, so keep:1 keeps that disabled state (#2762).
echo "$coord_status" | grep -q 'team-audit-daily: disabled' && check 'coordinator keeps an existing disabled team-audit-daily' true || check 'coordinator keeps an existing disabled team-audit-daily' false
echo "$coord_status" | grep -q 'team-audit-weekly: disabled' && check 'coordinator keeps an existing disabled team-audit-weekly' true || check 'coordinator keeps an existing disabled team-audit-weekly' false
echo "$coord_status" | grep -q 'self-regression-bottleneck: disabled' && check 'coordinator keeps an existing disabled self-regression-bottleneck' true || check 'coordinator keeps an existing disabled self-regression-bottleneck' false

# An owner opt-in survives a re-install: weekly-update turned on by hand stays on.
python3 - <<'PY'
import json, os
p = os.environ["FAKE_ORCA_STORE"]
d = json.load(open(p))
for a in d["automations"]:
    if a["name"] == "weekly-update":
        a["enabled"] = True
json.dump(d, open(p, "w"))
PY
keep_out=$(bash "$script" --install 2>&1)
echo "$keep_out" | grep -q 'weekly-update unchanged' && check 're-install leaves owner enabled weekly-update unchanged' true || check 're-install leaves owner enabled weekly-update unchanged' false
keep_status=$(bash "$script" --status)
echo "$keep_status" | grep -q 'weekly-update: enabled' && check 're-install keeps weekly-update enabled' true || check 're-install keeps weekly-update enabled' false

# Run now skips the precheck, so the prompt carries the same command and asks for its result line.
wrap_row=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "wrap-up-daily":
        print(json.dumps(a))
')
wrap_cmd=$(printf '%s' "$wrap_row" | python3 -c 'import json, sys; print(json.load(sys.stdin)["precheck"]["command"])')
wrap_prompt=$(printf '%s' "$wrap_row" | python3 -c 'import json, sys; print(json.load(sys.stdin)["prompt"])')
case "$wrap_cmd" in *'WRAP_UP_SCHEDULED_REPO_LIMIT=600 WRAP_UP_PRECHECK_TIMEOUT=600'*) check 'daily wrap-up gives each repo 600 s inside the 600 s precheck' true ;; *) check 'daily wrap-up gives each repo 600 s inside the 600 s precheck' false ;; esac
case "$wrap_cmd" in *' || exit $?; exit 1') check 'precheck passes the wrapper exit code to Orca' true ;; *) check 'precheck passes the wrapper exit code to Orca' false ;; esac
case "$wrap_prompt" in *"${wrap_cmd% || exit \$?; exit 1}"*) check 'manual run prompt runs the same wrapper command' true ;; *) check 'manual run prompt runs the same wrapper command' false ;; esac
case "$wrap_prompt" in *'always exits non zero'*) check 'manual run prompt no longer says it always exits non zero' false ;; *) check 'manual run prompt no longer says it always exits non zero' true ;; esac
# Run the prompt's command with the wrapper replaced by its exit code: 1 is ok, 2 is failed.
manual_cmd=$(printf '%s\n' "$wrap_prompt" | grep -F 'automation-precheck-wrapper.sh')
manual_rc() { local rc=0; bash -c "$(printf '%s' "$manual_cmd" | sed "s|bash '[^']*automation-precheck-wrapper.sh'.* --daily|sh -c 'exit $1'|")" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
[ "$(manual_rc 1)" -eq 0 ] && check 'manual run command exits 0 for an ok job' true || check 'manual run command exits 0 for an ok job' false
[ "$(manual_rc 2)" -ne 0 ] && check 'manual run command exits non zero for a failed job' true || check 'manual run command exits non zero for a failed job' false
case "$wrap_prompt" in *'"ok wrap-up-daily" or "FAILED wrap-up-daily"'*) check 'manual run prompt asks for the result line' true ;; *) check 'manual run prompt asks for the result line' false ;; esac
echo "$coord_status" | grep -q 'weekly-update: disabled' && check 'coordinator creates weekly-update disabled (owner opt-in)' true || check 'coordinator creates weekly-update disabled (owner opt-in)' false
[ "$(python3 -c 'import json, os; print(len(json.load(open(os.environ["FAKE_ORCA_STORE"]))["automations"]))')" -eq 11 ] \
  && check 'coordinator install has eleven automations' true || check 'coordinator install has eleven automations' false

fw_id=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "fleet-watch":
        print(a["id"]); break
')
"$tmp/bin/orca" automations run "$fw_id" --json >/dev/null
runs=$( "$tmp/bin/orca" automations runs --id "$fw_id" --json )
echo "$runs" | grep -q 'skipped_precheck' && check 'run history shows skipped_precheck' true || check 'run history shows skipped_precheck' false

un=$(bash "$script" --uninstall 2>&1)
echo "$un" | grep -q 'fleet-watch removed' && check 'uninstall removes fleet-watch' true || check 'uninstall removes fleet-watch' false
echo "$un" | grep -q 'wrap-up-daily removed' && check 'uninstall removes wrap-up-daily' true || check 'uninstall removes wrap-up-daily' false
echo "$un" | grep -q 'sync-team-skills-drift removed' && check 'uninstall removes sync drift' true || check 'uninstall removes sync drift' false
echo "$un" | grep -q 'team-audit-daily removed' && check 'uninstall removes team audit daily' true || check 'uninstall removes team audit daily' false
echo "$un" | grep -q 'team-audit-weekly removed' && check 'uninstall removes team audit weekly' true || check 'uninstall removes team audit weekly' false
echo "$un" | grep -q 'self-regression-bottleneck removed' && check 'uninstall removes self-regression-bottleneck' true || check 'uninstall removes self-regression-bottleneck' false
echo "$un" | grep -q 'weekly-update removed' && check 'uninstall removes weekly-update' true || check 'uninstall removes weekly-update' false
echo "$un" | grep -q 'fleet-toolchain removed' && check 'uninstall removes fleet-toolchain' true || check 'uninstall removes fleet-toolchain' false
echo "$un" | grep -q 'daily-program-1900 removed' && check 'uninstall removes daily-program-1900' true || check 'uninstall removes daily-program-1900' false
[ "$(python3 -c 'import json, os; print(len(json.load(open(os.environ["FAKE_ORCA_STORE"]))["automations"]))')" -eq 0 ] \
  && check 'uninstall empties store' true || check 'uninstall empties store' false

re=$(bash "$script" --install 2>&1)
echo "$re" | grep -q 'created' && check 'reinstall after uninstall recreates' true || check 'reinstall after uninstall recreates' false
# #1838: a new fleet-watch starts enabled on the coordinator; once the owner disables it, a re-install keeps it disabled.
# #2762: team-audit-daily and team-audit-weekly also use keep:1 on the coordinator (enabled by default, honors manual toggle-off).
fw_new=$(bash "$script" --status)
echo "$fw_new" | grep -q 'fleet-watch: enabled' && check 'coordinator creates fleet-watch enabled' true || check 'coordinator creates fleet-watch enabled' false
echo "$fw_new" | grep -q 'team-audit-daily: enabled' && check 'coordinator creates team-audit-daily enabled (keep:1)' true || check 'coordinator creates team-audit-daily enabled (keep:1)' false
echo "$fw_new" | grep -q 'team-audit-weekly: enabled' && check 'coordinator creates team-audit-weekly enabled (keep:1)' true || check 'coordinator creates team-audit-weekly enabled (keep:1)' false
echo "$fw_new" | grep -q 'self-regression-bottleneck: enabled' && check 'coordinator creates self-regression-bottleneck enabled (keep:1)' true || check 'coordinator creates self-regression-bottleneck enabled (keep:1)' false
python3 - <<'PY2'
import json, os
p = os.environ["FAKE_ORCA_STORE"]
d = json.load(open(p))
for a in d["automations"]:
    if a["name"] in ("fleet-watch", "team-audit-daily", "team-audit-weekly", "self-regression-bottleneck"):
        a["enabled"] = False
json.dump(d, open(p, "w"))
PY2
fw_keep=$(bash "$script" --install 2>&1)
echo "$fw_keep" | grep -q 'fleet-watch unchanged' && check 're-install leaves owner disabled fleet-watch unchanged' true || check 're-install leaves owner disabled fleet-watch unchanged' false
echo "$fw_keep" | grep -q 'team-audit-daily unchanged' && check 're-install leaves owner disabled team-audit-daily unchanged' true || check 're-install leaves owner disabled team-audit-daily unchanged' false
echo "$fw_keep" | grep -q 'team-audit-weekly unchanged' && check 're-install leaves owner disabled team-audit-weekly unchanged' true || check 're-install leaves owner disabled team-audit-weekly unchanged' false
echo "$fw_keep" | grep -q 'self-regression-bottleneck unchanged' && check 're-install leaves owner disabled self-regression-bottleneck unchanged' true || check 're-install leaves owner disabled self-regression-bottleneck unchanged' false
fw_kept=$(bash "$script" --status)
echo "$fw_kept" | grep -q 'fleet-watch: disabled' && check 're-install keeps fleet-watch disabled' true || check 're-install keeps fleet-watch disabled' false
echo "$fw_kept" | grep -q 'team-audit-daily: disabled' && check 're-install keeps team-audit-daily disabled' true || check 're-install keeps team-audit-daily disabled' false
echo "$fw_kept" | grep -q 'team-audit-weekly: disabled' && check 're-install keeps team-audit-weekly disabled' true || check 're-install keeps team-audit-weekly disabled' false
echo "$fw_kept" | grep -q 'self-regression-bottleneck: disabled' && check 're-install keeps self-regression-bottleneck disabled' true || check 're-install keeps self-regression-bottleneck disabled' false
python3 - <<'PY2'
import json, os
p = os.environ["FAKE_ORCA_STORE"]
d = json.load(open(p))
for a in d["automations"]:
    if a["name"] in ("fleet-watch", "team-audit-daily", "team-audit-weekly", "self-regression-bottleneck"):
        a["enabled"] = True
json.dump(d, open(p, "w"))
PY2

fleet_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "fleet-watch":
        print(a["precheck"]["command"])
        print(a["precheck"]["timeoutSeconds"])
        print(a["rrule"])
')
echo "$fleet_pc" | grep -q 'automation-precheck-wrapper.sh' && check 'fleet precheck uses trace wrapper' true || check 'fleet precheck uses trace wrapper' false
echo "$fleet_pc" | grep -q 'fleet-watch.py' && check 'fleet precheck runs fleet-watch.py' true || check 'fleet precheck runs fleet-watch.py' false
echo "$fleet_pc" | grep -q 'exit 1' && check 'fleet precheck ends with exit 1' true || check 'fleet precheck ends with exit 1' false
echo "$fleet_pc" | grep -q "$FLEET_WATCH_CONFIG" && check 'fleet precheck uses env config path' true || check 'fleet precheck uses env config path' false
echo "$fleet_pc" | grep -q '\*/5 \* \* \* \*' && check 'fleet-watch schedule is 5 min' true || check 'fleet-watch schedule is 5 min' false
echo "$fleet_pc" | grep -q '^280$' && check 'fleet-watch timeout 280' true || check 'fleet-watch timeout 280' false

wrap_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "wrap-up-daily":
        print(a["precheck"]["command"])
        print(a["rrule"])
')
echo "$wrap_pc" | grep -q 'automation-precheck-wrapper.sh' && check 'wrap precheck uses trace wrapper' true || check 'wrap precheck uses trace wrapper' false
echo "$wrap_pc" | grep -q 'wrap-up.sh' && check 'wrap precheck runs wrap-up.sh --daily' true || check 'wrap precheck runs wrap-up.sh --daily' false
echo "$wrap_pc" | grep -q '0 10,22 \* \* \*' && check 'wrap-up schedule is twice a day at 10:00 and 22:00' true || check 'wrap-up schedule is twice a day at 10:00 and 22:00' false

echo "$wrap_pc" | grep -q 'WRAP_UP_ISSUE_REPO=mingster/agent-state' && check 'wrap precheck defaults WRAP_UP_ISSUE_REPO to the private agent-state repo' true || check 'wrap precheck defaults WRAP_UP_ISSUE_REPO to the private agent-state repo' false

# WRAP_UP_ISSUE_REPO is passed from automations.env when set.
printf '%s\n' \
  "DOTFILES_DIR=$DOTFILES_DIR" \
  "FLEET_WATCH_CONFIG=$FLEET_WATCH_CONFIG" \
  "FLEET_WATCH_STATE=$FLEET_WATCH_STATE" \
  "FLEET_WATCH_PRECHECK_LOG=$FLEET_WATCH_PRECHECK_LOG" \
  "WRAP_UP_ISSUE_REPO=owner/private-issues" \
  >"$FLEET_AUTOMATIONS_ENV"
bash "$script" --install >/dev/null 2>&1
wrap_issue_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "wrap-up-daily":
        print(a["precheck"]["command"])
')
echo "$wrap_issue_pc" | grep -q 'WRAP_UP_ISSUE_REPO=owner/private-issues' && check 'wrap precheck passes WRAP_UP_ISSUE_REPO from automations.env' true || check 'wrap precheck passes WRAP_UP_ISSUE_REPO from automations.env' false

# A host without the Orca app is skipped with a clear message and exits 0.
no_orca_store="$tmp/no-orca-store.json"
no_orca_rc=0
mkdir -p "$tmp/mac-bin" "$tmp/linux-bin"
printf '#!/bin/sh\n[ "$1" = -s ] && { echo Darwin; exit 0; }\necho testmac\n' > "$tmp/mac-bin/uname"
printf '#!/bin/sh\n[ "$1" = -s ] && { echo Linux; exit 0; }\necho testlinux\n' > "$tmp/linux-bin/uname"
printf '#!/bin/sh\necho "$*" >> "%s/systemctl.log"\n' "$tmp" > "$tmp/linux-bin/systemctl"
chmod +x "$tmp/mac-bin/uname" "$tmp/linux-bin/uname" "$tmp/linux-bin/systemctl"
no_orca_out=$(env -u ORCA_CLI_COMMAND FLEET_ORCA_APP_BIN="$tmp/no-orca-app" FAKE_ORCA_STORE="$no_orca_store" HOME="$tmp/no-orca-home" PATH="$tmp/mac-bin:/usr/bin:/bin" DOTFILES_DIR="$root" bash "$script" --install 2>&1) || no_orca_rc=$?
check 'host without Orca app exits 0' test "$no_orca_rc" -eq 0
echo "$no_orca_out" | grep -iq 'skip.*orca' && check 'host without Orca app prints clear skip message' true || check 'host without Orca app prints clear skip message' false
check 'host without Orca app leaves store untouched' test ! -f "$no_orca_store"

sync_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "sync-team-skills-drift":
        print(a["precheck"]["command"])
        print(a["rrule"])
')
echo "$sync_pc" | grep -q 'automation-precheck-sync-drift' && check 'sync precheck script' true || check 'sync precheck script' false
echo "$sync_pc" | grep -q '0 6 \* \* \*' && check 'sync drift schedule daily' true || check 'sync drift schedule daily' false

audit_daily_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "team-audit-daily":
        print(a["precheck"]["command"])
        print(a["precheck"]["timeoutSeconds"])
        print(a["rrule"])
')
echo "$audit_daily_pc" | grep -q 'automation-precheck-wrapper.sh' && check 'team-audit-daily precheck uses trace wrapper' true || check 'team-audit-daily precheck uses trace wrapper' false
echo "$audit_daily_pc" | grep -q 'automation-precheck-team-audit-daily.sh' && check 'team-audit-daily precheck script' true || check 'team-audit-daily precheck script' false
echo "$audit_daily_pc" | grep -q 'exit 1' && check 'team-audit-daily precheck ends with exit 1' true || check 'team-audit-daily precheck ends with exit 1' false
echo "$audit_daily_pc" | grep -q '^30 6 \* \* \*$' && check 'team-audit-daily schedule daily 06:30' true || check 'team-audit-daily schedule daily 06:30' false
echo "$audit_daily_pc" | grep -q '^600$' && check 'team-audit-daily timeout 600' true || check 'team-audit-daily timeout 600' false

audit_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "team-audit-weekly":
        print(a["precheck"]["command"])
        print(a["precheck"]["timeoutSeconds"])
        print(a["rrule"])
')
echo "$audit_pc" | grep -q 'automation-precheck-wrapper.sh' && check 'team audit precheck uses trace wrapper' true || check 'team audit precheck uses trace wrapper' false
echo "$audit_pc" | grep -q 'automation-precheck-team-audit-weekly.sh' && check 'team audit precheck script' true || check 'team audit precheck script' false
echo "$audit_pc" | grep -q 'exit 1' && check 'team audit precheck ends with exit 1' true || check 'team audit precheck ends with exit 1' false
echo "$audit_pc" | grep -q '^0 7 \* \* 1$' && check 'team audit schedule weekly monday' true || check 'team audit schedule weekly monday' false
echo "$audit_pc" | grep -q '^600$' && check 'team audit timeout 600' true || check 'team audit timeout 600' false

# #3362: self-regression-bottleneck runs every 2 hours on the coordinator and surfaces non-zero failures.
sr_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "self-regression-bottleneck":
        print(a["precheck"]["command"])
        print(a["precheck"]["timeoutSeconds"])
        print(a["rrule"])
')
echo "$sr_pc" | grep -q 'automation-precheck-wrapper.sh' && check 'self-regression-bottleneck precheck uses trace wrapper' true || check 'self-regression-bottleneck precheck uses trace wrapper' false
echo "$sr_pc" | grep -q 'self-regression-daily-brief.py' && echo "$sr_pc" | grep -q -- '--bottleneck-check' && check 'self-regression-bottleneck precheck runs self-regression-daily-brief.py --bottleneck-check' true || check 'self-regression-bottleneck precheck runs self-regression-daily-brief.py --bottleneck-check' false
echo "$sr_pc" | grep -q '</dev/null' && check 'self-regression-bottleneck precheck redirects stdin from /dev/null' true || check 'self-regression-bottleneck precheck redirects stdin from /dev/null' false
echo "$sr_pc" | grep -q 'ORCA_CLI_COMMAND=' && check 'self-regression-bottleneck precheck passes ORCA_CLI_COMMAND' true || check 'self-regression-bottleneck precheck passes ORCA_CLI_COMMAND' false
echo "$sr_pc" | grep -q "FLEET_WATCH_CONFIG=$FLEET_WATCH_CONFIG" && check 'self-regression-bottleneck precheck passes FLEET_WATCH_CONFIG' true || check 'self-regression-bottleneck precheck passes FLEET_WATCH_CONFIG' false
echo "$sr_pc" | grep -q 'exit 1' && check 'self-regression-bottleneck precheck ends with exit 1' true || check 'self-regression-bottleneck precheck ends with exit 1' false
echo "$sr_pc" | grep -q '^0 \*/2 \* \* \*$' && check 'self-regression-bottleneck schedule is every 2 hours' true || check 'self-regression-bottleneck schedule is every 2 hours' false
echo "$sr_pc" | grep -q '^120$' && check 'self-regression-bottleneck timeout 120' true || check 'self-regression-bottleneck timeout 120' false

# Run the real generated precheck command end-to-end against a stub brief script (#3383).
sr_dot="$tmp/sr-dotfiles"
sr_cfg="$tmp/sr-fleet-watch.json"
sr_env="$tmp/sr-automations.env"
sr_store="$tmp/sr-automations.json"
sr_log="$tmp/sr-bottleneck.log"
mkdir -p "$sr_dot/script/lib"
touch "$sr_dot/script/fleet-watch.py"
cp "$root/script/host-telemetry.sh" "$sr_dot/script/"
cp "$root/script/automation-precheck-wrapper.sh" "$sr_dot/script/"
cp "$root/script/lib/dotfiles-fresh.sh" "$sr_dot/script/lib/"
cat >"$sr_dot/script/self-regression-daily-brief.py" <<'PY'
import os, sys
if os.environ.get("SR_STUB_READ_STDIN") == "1":
    data = sys.stdin.read()
    assert data == "", f"expected empty stdin, got {data!r}"
if os.environ.get("SR_STUB_OUT"):
    print(os.environ["SR_STUB_OUT"])
if os.environ.get("SR_STUB_ERR"):
    print(os.environ["SR_STUB_ERR"], file=sys.stderr)
sys.exit(int(os.environ.get("SR_STUB_EXIT", "0")))
PY
printf '{"runs":[]}\n' >"$sr_cfg"
printf '%s\n' \
  "DOTFILES_DIR=$sr_dot" \
  "FLEET_WATCH_CONFIG=$sr_cfg" \
  "FLEET_WATCH_STATE=$FLEET_WATCH_STATE" \
  "FLEET_WATCH_PRECHECK_LOG=$FLEET_WATCH_PRECHECK_LOG" \
  "SELF_REGRESSION_BOTTLENECK_LOG=$sr_log" \
  >"$sr_env"
FLEET_AUTOMATIONS_ENV="$sr_env" FAKE_ORCA_STORE="$sr_store" bash "$script" --install >/dev/null
sr_real_cmd=$(FAKE_ORCA_STORE="$sr_store" python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
print(next(a["precheck"]["command"] for a in d["automations"] if a["name"] == "self-regression-bottleneck"))
')

# Ok path with stdin read proves </dev/null prevents blocking and exits 1 (ok).
sr_ok_rc=0
sr_ok_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_READ_STDIN=1 SR_STUB_OUT='bottlenecks=0 escalation=none' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" <<<'must-not-be-read' 2>&1) || sr_ok_rc=$?
check 'self-regression-bottleneck precheck ok exits 1 and receives empty stdin' test "$sr_ok_rc" -eq 1
echo "$sr_ok_out" | grep -q '^ok self-regression-bottleneck:' && check 'self-regression-bottleneck precheck ok prints ok line' true || check 'self-regression-bottleneck precheck ok prints ok line' false

# Negative path: escalation=failed with exit 0 must exit 2 (FAILED).
sr_ef_rc=0
sr_ef_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_OUT='bottlenecks=1 new=1 escalation=failed' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" 2>&1) || sr_ef_rc=$?
check 'self-regression-bottleneck escalation=failed with exit 0 exits 2' test "$sr_ef_rc" -eq 2
echo "$sr_ef_out" | grep -q '^FAILED self-regression-bottleneck:' && echo "$sr_ef_out" | grep -q 'escalation=failed' && check 'self-regression-bottleneck escalation=failed prints FAILED line and reason' true || check 'self-regression-bottleneck escalation=failed prints FAILED line and reason' false

# Control: escalation=sent with exit 0 exits 1 (ok).
sr_sent_rc=0
sr_sent_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_OUT='bottlenecks=1 new=1 escalation=sent' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" 2>&1) || sr_sent_rc=$?
check 'self-regression-bottleneck escalation=sent with exit 0 exits 1' test "$sr_sent_rc" -eq 1
echo "$sr_sent_out" | grep -q '^ok self-regression-bottleneck:' && check 'self-regression-bottleneck escalation=sent prints ok line' true || check 'self-regression-bottleneck escalation=sent prints ok line' false

# Control: escalation=deduped with exit 0 exits 1 (ok).
sr_dedup_rc=0
sr_dedup_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_OUT='bottlenecks=2 escalation=deduped' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" 2>&1) || sr_dedup_rc=$?
check 'self-regression-bottleneck escalation=deduped with exit 0 exits 1' test "$sr_dedup_rc" -eq 1
echo "$sr_dedup_out" | grep -q '^ok self-regression-bottleneck:' && check 'self-regression-bottleneck escalation=deduped prints ok line' true || check 'self-regression-bottleneck escalation=deduped prints ok line' false

# D1: escalation=skipped (e.g. empty runs:[] or corrupt JSON config) with exit 0 must exit 2 (FAILED).
sr_es_rc=0
sr_es_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_OUT='bottlenecks=1 new=1 escalation=skipped' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" 2>&1) || sr_es_rc=$?
check 'self-regression-bottleneck escalation=skipped with exit 0 exits 2' test "$sr_es_rc" -eq 2
echo "$sr_es_out" | grep -q '^FAILED self-regression-bottleneck:' && echo "$sr_es_out" | grep -q 'escalation=skipped' && check 'self-regression-bottleneck escalation=skipped prints FAILED line and reason' true || check 'self-regression-bottleneck escalation=skipped prints FAILED line and reason' false

# D2: empty output with exit 0 must exit 2 (FAILED).
sr_empty_rc=0
sr_empty_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_OUT='' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" 2>&1) || sr_empty_rc=$?
check 'self-regression-bottleneck empty output with exit 0 exits 2' test "$sr_empty_rc" -eq 2
echo "$sr_empty_out" | grep -q '^FAILED self-regression-bottleneck:' && echo "$sr_empty_out" | grep -q 'missing escalation status' && check 'self-regression-bottleneck empty output prints FAILED line and reason' true || check 'self-regression-bottleneck empty output prints FAILED line and reason' false

# Negative path: unknown escalation status with exit 0 must exit 2 (FAILED).
sr_unk_rc=0
sr_unk_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_OUT='bottlenecks=1 new=1 escalation=weird' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" 2>&1) || sr_unk_rc=$?
check 'self-regression-bottleneck unknown escalation status with exit 0 exits 2' test "$sr_unk_rc" -eq 2
echo "$sr_unk_out" | grep -q '^FAILED self-regression-bottleneck:' && echo "$sr_unk_out" | grep -q 'escalation=weird' && check 'self-regression-bottleneck unknown escalation status prints FAILED line and reason' true || check 'self-regression-bottleneck unknown escalation status prints FAILED line and reason' false

# Negative path: bottlenecks=unknown with exit 0 must exit 2 (FAILED).
sr_bu_rc=0
sr_bu_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_OUT='bottlenecks=unknown escalation=none' SR_STUB_ERR='self-regression-daily-brief: github failed' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" 2>&1) || sr_bu_rc=$?
check 'self-regression-bottleneck bottlenecks=unknown with exit 0 exits 2' test "$sr_bu_rc" -eq 2
echo "$sr_bu_out" | grep -q '^FAILED self-regression-bottleneck:' && echo "$sr_bu_out" | grep -q 'bottlenecks=unknown' && check 'self-regression-bottleneck bottlenecks=unknown prints FAILED line and reason' true || check 'self-regression-bottleneck bottlenecks=unknown prints FAILED line and reason' false

# Negative path: missing FLEET_WATCH_CONFIG must exit 2 (FAILED).
rm -f "$sr_cfg"
sr_mc_rc=0
sr_mc_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_OUT='bottlenecks=0 escalation=none' SR_STUB_EXIT=0 \
  bash -c "$sr_real_cmd" 2>&1) || sr_mc_rc=$?
check 'self-regression-bottleneck missing FLEET_WATCH_CONFIG exits 2' test "$sr_mc_rc" -eq 2
echo "$sr_mc_out" | grep -q '^FAILED self-regression-bottleneck:' && echo "$sr_mc_out" | grep -q 'missing or unreadable FLEET_WATCH_CONFIG' && check 'self-regression-bottleneck missing FLEET_WATCH_CONFIG prints FAILED line and reason' true || check 'self-regression-bottleneck missing FLEET_WATCH_CONFIG prints FAILED line and reason' false
printf '{"runs":[]}\n' >"$sr_cfg"

# Negative path: non-zero exit must exit 2 (FAILED).
sr_fail_rc=0
sr_fail_out=$(DOTFILES_FRESH_DONE=1 SR_STUB_EXIT=3 bash -c "$sr_real_cmd" 2>&1) || sr_fail_rc=$?
check 'self-regression-bottleneck precheck surfaces non-zero exit as 2' test "$sr_fail_rc" -eq 2
echo "$sr_fail_out" | grep -q '^FAILED self-regression-bottleneck: failed inner exit 3' && check 'self-regression-bottleneck precheck prints FAILED line on non-zero exit' true || check 'self-regression-bottleneck precheck prints FAILED line on non-zero exit' false

# Negative path: missing brief script must exit 2 (FAILED).
rm -f "$sr_dot/script/self-regression-daily-brief.py"
sr_miss_rc=0
sr_miss_out=$(DOTFILES_FRESH_DONE=1 bash -c "$sr_real_cmd" 2>&1) || sr_miss_rc=$?
check 'self-regression-bottleneck missing script exits 2 (never silent 0 or 1)' test "$sr_miss_rc" -eq 2
echo "$sr_miss_out" | grep -q '^FAILED self-regression-bottleneck:' && check 'self-regression-bottleneck missing script prints FAILED line' true || check 'self-regression-bottleneck missing script prints FAILED line' false

# Negative path: fresh install on a non-coordinator spoke creates both team-audit jobs disabled (never enabled).
spoke_store="$tmp/spoke-automations.json"
FAKE_HOSTNAME=spoke-host FAKE_ORCA_STORE="$spoke_store" bash "$script" --install >/dev/null 2>&1
spoke_audit_ok=0
if FAKE_ORCA_STORE="$spoke_store" python3 - <<'PY'
import json, os, sys
by_name = {a["name"]: a for a in json.load(open(os.environ["FAKE_ORCA_STORE"]))["automations"]}
d = by_name.get("team-audit-daily") or {}
w = by_name.get("team-audit-weekly") or {}
sr = by_name.get("self-regression-bottleneck") or {}
if d.get("enabled") is not False or w.get("enabled") is not False or sr.get("enabled") is not False:
    sys.exit(1)
if d.get("rrule") != "30 6 * * *" or w.get("rrule") != "0 7 * * 1" or sr.get("rrule") != "0 */2 * * *":
    sys.exit(1)
PY
then
  spoke_audit_ok=1
fi
check 'non-coordinator spoke fresh install keeps team-audit-daily, team-audit-weekly and self-regression-bottleneck disabled' test "$spoke_audit_ok" -eq 1

# Precheck wrapper smoke tests for team-audit-daily and team-audit-weekly (#2762).
ta_dot="$tmp/ta-dotfiles"
mkdir -p "$ta_dot/script"
cp "$root/script/automation-precheck-team-audit-daily.sh" "$root/script/automation-precheck-team-audit-weekly.sh" "$ta_dot/script/"
cat >"$ta_dot/script/team-audit.sh" <<'EOS'
#!/usr/bin/env bash
printf 'args=%s\n' "$*"
printf 'metrics=%s\n' "${TEAM_AUDIT_RUN_METRICS-unset}"
printf '%s\n' "${STUB_AUDIT_OUT:-}"
exit "${STUB_AUDIT_EXIT:-0}"
EOS
chmod +x "$ta_dot/script/team-audit.sh"
: >"$ta_dot/script/team-audit-metrics.ts"
ta_daily_log="$tmp/ta-daily.log"
ta_daily_sum="$tmp/ta-daily.sum"
ta_weekly_log="$tmp/ta-weekly.log"
ta_weekly_sum="$tmp/ta-weekly.sum"

DOTFILES="$ta_dot" TEAM_AUDIT_DAILY_LOG="$ta_daily_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_daily_sum" \
  STUB_AUDIT_OUT=$'FINDING ci-perf: slow\nAUTO-FILE FILED ci-perf: https://example.test/1\nAUTO-FILE DIGEST-ONLY receipt (r1): missing trailer\nWARN labels: skipped' \
  bash "$ta_dot/script/automation-precheck-team-audit-daily.sh"
check 'daily precheck passes --check --auto-file' grep -q '^args=--check --auto-file$' "$ta_daily_log"
check 'daily precheck emits structured digest line' grep -q '^digest: findings=1 warns=1 filed=1 escalated=0 circuit_breaker=0 rate_cap=0 dedup=0 cooldown=0 refused=0 digest_only=1 exit=0$' "$ta_daily_log"
check 'daily precheck emits one-line summary' grep -q '^findings=1 filed=1 escalated=0 digest=1 refused=0 circuit_breaker=0 dedup=0 cooldown=0 rate_cap=0 warns=1$' "$ta_daily_sum"

: >"$ta_daily_log"; : >"$ta_daily_sum"
DOTFILES="$ta_dot" TEAM_AUDIT_DAILY_LOG="$ta_daily_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_daily_sum" \
  STUB_AUDIT_OUT='AUTO-FILE CLEAN: no actionable findings' STUB_AUDIT_EXIT=0 \
  bash "$ta_dot/script/automation-precheck-team-audit-daily.sh"
check 'daily precheck clean run emits clean summary' grep -q '^clean: findings=0 filed=0 escalated=0 digest=0 warns=0$' "$ta_daily_sum"

: >"$ta_daily_log"; : >"$ta_daily_sum"
DOTFILES="$ta_dot" TEAM_AUDIT_DAILY_LOG="$ta_daily_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_daily_sum" \
  STUB_AUDIT_OUT=$'AUTO-FILE REFUSED fp1: brief-lint failed\nAUTO-FILE CIRCUIT-BREAKER fp2: open\nAUTO-FILE RATE-CAP fp3: cap\nAUTO-FILE DEDUP fp4: open #1\nAUTO-FILE COOLDOWN fp5: cooldown' STUB_AUDIT_EXIT=0 \
  bash "$ta_dot/script/automation-precheck-team-audit-daily.sh"
check 'daily precheck suppressed auto-file does not report clean' bash -c '! grep -q "^clean:" "$1"' _ "$ta_daily_sum"
check 'daily precheck suppressed auto-file summary includes counts' grep -q '^findings=0 filed=0 escalated=0 digest=0 refused=1 circuit_breaker=1 dedup=1 cooldown=1 rate_cap=1 warns=0$' "$ta_daily_sum"

: >"$ta_daily_log"; : >"$ta_daily_sum"
DOTFILES="$ta_dot" TEAM_AUDIT_DAILY_LOG="$ta_daily_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_daily_sum" \
  STUB_AUDIT_OUT='FINDING sync: bad' STUB_AUDIT_EXIT=2 \
  bash "$ta_dot/script/automation-precheck-team-audit-daily.sh"
check 'daily precheck nonzero exit marks summary as team-audit findings' grep -q '^team-audit findings (exit 2): findings=1 filed=0 escalated=0 digest=0 refused=0 circuit_breaker=0 warns=0$' "$ta_daily_sum"
check 'daily precheck -h prints usage and exits 0' bash -c 'out=$(bash "$1" -h) && [ "$out" = "Usage: automation-precheck-team-audit-daily.sh [-h|--help]" ]' _ "$ta_dot/script/automation-precheck-team-audit-daily.sh"
ta_bad_rc=0
bash "$ta_dot/script/automation-precheck-team-audit-daily.sh" --bogus >/dev/null 2>&1 || ta_bad_rc=$?
check 'daily precheck unknown arg exits 2' test "$ta_bad_rc" -eq 2

ta_daily_log_dir="$tmp/ta-daily-is-dir"
mkdir -p "$ta_daily_log_dir"
: >"$ta_daily_sum"
ta_daily_logfail_rc=0
DOTFILES="$ta_dot" TEAM_AUDIT_DAILY_LOG="$ta_daily_log_dir" AUTOMATION_TRACE_SUMMARY_FILE="$ta_daily_sum" \
  STUB_AUDIT_OUT='AUTO-FILE CLEAN: ok' STUB_AUDIT_EXIT=0 \
  bash "$ta_dot/script/automation-precheck-team-audit-daily.sh" 2>/dev/null || ta_daily_logfail_rc=$?
check 'daily precheck does not mask log write failure as exit 0' test "$ta_daily_logfail_rc" -ne 0

DOTFILES="$ta_dot" TEAM_AUDIT_WEEKLY_LOG="$ta_weekly_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_weekly_sum" \
  STUB_AUDIT_OUT=$'## Problems with evidence\n- receipt: missing trailer\n- wording: bad\n- gap, not checked: labels: skipped\n- model-family drop detected (logged 2026-12-20, count 1, evidence e1, ticket -, status open)\n\n## Proposals with a recommended option\n- receipt: missing trailer\n  Recommended: A, ask owner. B, revert.\n- wording: bad\n  Recommended: A, reword. B, allow.\n- model-family drop detected: Recommended: A, keep observing.\n\n## Stage times\nWARN tier0-audit: report failed for org/repo' STUB_AUDIT_EXIT=1 \
  bash "$ta_dot/script/automation-precheck-team-audit-weekly.sh"
check 'weekly precheck passes --report' grep -q '^args=--report$' "$ta_weekly_log"
check 'weekly precheck parses real --report without double-counting proposals' grep -q '^digest: findings=2 warns=2 receipt=1 digest_only=2 metrics=' "$ta_weekly_log"
check 'weekly precheck nonzero exit marks summary as team-audit findings' grep -q '^team-audit findings (exit 1): findings=2 warns=2 receipt=1 digest_only=2 metrics=' "$ta_weekly_sum"

: >"$ta_weekly_log"; : >"$ta_weekly_sum"
DOTFILES="$ta_dot" TEAM_AUDIT_WEEKLY_LOG="$ta_weekly_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_weekly_sum" \
  STUB_AUDIT_OUT=$'## Problems with evidence\n- gap, not checked: transcripts of hosts other than the coordinator' STUB_AUDIT_EXIT=0 \
  bash "$ta_dot/script/automation-precheck-team-audit-weekly.sh"
check 'weekly precheck rc=0 with warns does not print clean' bash -c '! grep -q "^clean:" "$1"' _ "$ta_weekly_sum"
check 'weekly precheck rc=0 with warns emits counts summary' grep -q '^findings=0 warns=1 receipt=0 digest_only=0 metrics=' "$ta_weekly_sum"

: >"$ta_weekly_log"; : >"$ta_weekly_sum"
DOTFILES="$ta_dot" TEAM_AUDIT_WEEKLY_LOG="$ta_weekly_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_weekly_sum" \
  STUB_AUDIT_OUT=$'## Problems with evidence\n- model-family drop detected (logged 2026-12-20, count 1, evidence e1, ticket -, status open)\n## Proposals with a recommended option\n- model-family drop detected: Recommended: A, keep observing.' STUB_AUDIT_EXIT=0 \
  bash "$ta_dot/script/automation-precheck-team-audit-weekly.sh"
check 'weekly precheck rc=0 with digest_only does not print clean' bash -c '! grep -q "^clean:" "$1"' _ "$ta_weekly_sum"
check 'weekly precheck rc=0 with digest_only emits counts summary' grep -q '^findings=0 warns=0 receipt=0 digest_only=1 metrics=' "$ta_weekly_sum"

: >"$ta_weekly_log"; : >"$ta_weekly_sum"
DOTFILES="$ta_dot" TEAM_AUDIT_WEEKLY_LOG="$ta_weekly_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_weekly_sum" \
  STUB_AUDIT_OUT=$'FINDING receipt: raw fallback\nWARN labels: raw warn' STUB_AUDIT_EXIT=1 \
  bash "$ta_dot/script/automation-precheck-team-audit-weekly.sh"
check 'weekly precheck keeps compatibility for raw FINDING and WARN lines' grep -q '^digest: findings=1 warns=1 receipt=1 digest_only=1 metrics=' "$ta_weekly_log"

: >"$ta_weekly_log"; : >"$ta_weekly_sum"
DOTFILES="$ta_dot" TEAM_AUDIT_WEEKLY_LOG="$ta_weekly_log" AUTOMATION_TRACE_SUMMARY_FILE="$ta_weekly_sum" \
  STUB_AUDIT_OUT='team-audit: clean' STUB_AUDIT_EXIT=0 \
  bash "$ta_dot/script/automation-precheck-team-audit-weekly.sh"
check 'weekly precheck clean run emits clean summary' grep -q '^clean: findings=0 warns=0 receipt=0 digest_only=0 metrics=' "$ta_weekly_sum"

ta_weekly_log_dir="$tmp/ta-weekly-is-dir"
mkdir -p "$ta_weekly_log_dir"
: >"$ta_weekly_sum"
ta_weekly_logfail_rc=0
DOTFILES="$ta_dot" TEAM_AUDIT_WEEKLY_LOG="$ta_weekly_log_dir" AUTOMATION_TRACE_SUMMARY_FILE="$ta_weekly_sum" \
  STUB_AUDIT_OUT='team-audit: clean' STUB_AUDIT_EXIT=0 \
  bash "$ta_dot/script/automation-precheck-team-audit-weekly.sh" 2>/dev/null || ta_weekly_logfail_rc=$?
check 'weekly precheck does not mask log write failure as exit 0' test "$ta_weekly_logfail_rc" -ne 0

# Through automation-precheck-wrapper.sh, daily clean exits 1 (ok) and weekly findings exit 2 (FAILED).
ta_wrap_daily_rc=0
ta_wrap_daily_out=$(DOTFILES="$ta_dot" TEAM_AUDIT_DAILY_LOG="$ta_daily_log" STUB_AUDIT_OUT='AUTO-FILE CLEAN: ok' STUB_AUDIT_EXIT=0 \
  bash "$root/script/automation-precheck-wrapper.sh" team-audit-daily "$ta_daily_log" -- \
  env DOTFILES="$ta_dot" TEAM_AUDIT_DAILY_LOG="$ta_daily_log" bash "$ta_dot/script/automation-precheck-team-audit-daily.sh" 2>&1) || ta_wrap_daily_rc=$?
check 'daily via wrapper ok exits 1 with ok summary' test "$ta_wrap_daily_rc" -eq 1
echo "$ta_wrap_daily_out" | grep -q '^ok team-audit-daily: clean:' && check 'daily via wrapper prints clean one-line summary' true || check 'daily via wrapper prints clean one-line summary' false

ta_wrap_weekly_rc=0
ta_wrap_weekly_out=$(DOTFILES="$ta_dot" TEAM_AUDIT_WEEKLY_LOG="$ta_weekly_log" STUB_AUDIT_OUT=$'## Problems with evidence\n- receipt: missing\n## Proposals with a recommended option\n- receipt: missing' STUB_AUDIT_EXIT=1 \
  bash "$root/script/automation-precheck-wrapper.sh" team-audit-weekly "$ta_weekly_log" -- \
  env DOTFILES="$ta_dot" TEAM_AUDIT_WEEKLY_LOG="$ta_weekly_log" bash "$ta_dot/script/automation-precheck-team-audit-weekly.sh" 2>&1) || ta_wrap_weekly_rc=$?
check 'weekly via wrapper findings exits 2 with FAILED summary' test "$ta_wrap_weekly_rc" -eq 2
echo "$ta_wrap_weekly_out" | grep -q '^FAILED team-audit-weekly: team-audit findings (exit 1): findings=1 warns=0 receipt=1 digest_only=1 metrics=' && check 'weekly via wrapper prints FAILED one-line summary' true || check 'weekly via wrapper prints FAILED one-line summary' false

weekly_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "weekly-update":
        print(a["precheck"]["command"])
        print(a["rrule"])
')
echo "$weekly_pc" | grep -q 'automation-precheck-weekly-update' && check 'weekly-update precheck script' true || check 'weekly-update precheck script' false
echo "$weekly_pc" | grep -q '0 8 \* \* 1' && check 'weekly-update schedule monday 08:00' true || check 'weekly-update schedule monday 08:00' false

toolchain_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "fleet-toolchain":
        print(a["precheck"]["command"])
        print(a["rrule"])
')
echo "$toolchain_pc" | grep -q 'automation-precheck-wrapper.sh' && check 'fleet-toolchain precheck uses trace wrapper' true || check 'fleet-toolchain precheck uses trace wrapper' false
echo "$toolchain_pc" | grep -q 'fleet-pull.sh' && check 'fleet-toolchain precheck runs fleet-pull.sh' true || check 'fleet-toolchain precheck runs fleet-pull.sh' false
echo "$toolchain_pc" | grep -q 'fleet-toolchain-check.sh.*--apply' && check 'fleet-toolchain precheck runs fleet-toolchain-check.sh --apply' true || check 'fleet-toolchain precheck runs fleet-toolchain-check.sh --apply' false
echo "$toolchain_pc" | grep -qE '0 [0-9]+ \* \* \*' && check 'fleet-toolchain schedule is daily' true || check 'fleet-toolchain schedule is daily' false

staging_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a["name"] == "daily-program-1900":
        print(a["precheck"]["command"])
        print(a["rrule"])
        print(a.get("timezone") or "")
')
echo "$staging_pc" | grep -q 'automation-precheck-wrapper.sh' && check 'daily-program-1900 precheck uses trace wrapper' true || check 'daily-program-1900 precheck uses trace wrapper' false
echo "$staging_pc" | grep -q 'automation-precheck-staging-daily.sh' && check 'daily-program-1900 precheck runs automation-precheck-staging-daily.sh' true || check 'daily-program-1900 precheck runs automation-precheck-staging-daily.sh' false
echo "$staging_pc" | grep -q 'exit 1' && check 'daily-program-1900 precheck ends with exit 1' true || check 'daily-program-1900 precheck ends with exit 1' false
echo "$staging_pc" | grep -q '^0 19 \* \* \*$' && check 'daily-program-1900 schedule is 0 19 * * *' true || check 'daily-program-1900 schedule is 0 19 * * *' false
echo "$staging_pc" | grep -q '^Asia/Taipei$' && check 'daily-program-1900 timezone defaults to Asia/Taipei' true || check 'daily-program-1900 timezone defaults to Asia/Taipei' false

# #2906: fleet-health-daily writes the report team-audit-daily reads, so it runs first and only on the coordinator.
fh_row() { python3 -c '
import json, os
for a in json.load(open(os.environ["FAKE_ORCA_STORE"]))["automations"]:
    if a["name"] == "fleet-health-daily":
        print(a["id"], a["rrule"], a["enabled"], a["precheck"]["timeoutSeconds"], a["precheck"]["command"], sep="\n")'; }
rm -f "$FAKE_ORCA_STORE"
FAKE_HOSTNAME=spoke bash "$script" --install >/dev/null 2>&1
check 'fleet-health-daily is disabled off the coordinator' test "$(fh_row | sed -n 3p)" = False
FAKE_HOSTNAME=coord-host bash "$script" --install >/dev/null 2>&1
fh_first=$(fh_row)
if [ "$(uname -s)" = Darwin ]; then
  check 'fleet-health-daily Orca job is disabled on macOS coordinator (replaced by LaunchAgent)' test "$(sed -n 3p <<<"$fh_first")" = False
else
  check 'fleet-health-daily is enabled on the coordinator' test "$(sed -n 3p <<<"$fh_first")" = True
fi
check 'fleet-health-daily runs at 04:00 and 16:00' test "$(sed -n 2p <<<"$fh_first")" = '0 4,16 * * *'
check 'fleet-health-daily recovers what it can' grep -q -- '--auto-heal' <<<"$fh_first"
check 'fleet-health-daily fits the Orca 600s cap' test "$(sed -n 4p <<<"$fh_first")" -le 600
check 'fleet-health-daily uses the trace wrapper' grep -q 'automation-precheck-wrapper.sh' <<<"$fh_first"
check 'fleet-health-daily writes where team-audit.sh reads' grep -qF "script/fleet-health-check.sh --out-dir $HOME/.local/state/agent-team" <<<"$fh_first"
check 'fleet-health-daily passes no database probe by default' bash -c '! grep -q FLEET_HEALTH_DB_PROBE <<<"$1"' _ "$fh_first"
fh_again=$(FAKE_HOSTNAME=coord-host bash "$script" --install 2>&1)
check 'a second install leaves fleet-health-daily unchanged' grep -q 'fleet-health-daily unchanged' <<<"$fh_again"
check 'a second install keeps the same fleet-health-daily entry' test "$(fh_row)" = "$fh_first"
FAKE_HOSTNAME=coord-host FLEET_HEALTH_DB_PROBE='db.example:5432, db2.example:5433' bash "$script" --install >/dev/null 2>&1
check 'fleet-health-daily passes the database targets' bash -c 'grep -q "FLEET_HEALTH_DB_PROBE=db.example:5432.*db2.example:5433" <<<"$1"' _ "$(fh_row)"
fh_before=$(cat "$FAKE_ORCA_STORE"); fh_rc=0
fh_bad=$(FAKE_HOSTNAME=coord-host FLEET_HEALTH_DB_PROBE='postgres://app:PLANTEDSECRET@db.example:5432/x' bash "$script" --install 2>&1) || fh_rc=$?
check 'a database URL is refused' test "$fh_rc" -eq 2
check 'the refusal never prints the URL' bash -c '[[ "$1" == *"host:port only"* && "$1" != *PLANTEDSECRET* ]]' _ "$fh_bad"
check 'the refusal changes no automation' test "$(cat "$FAKE_ORCA_STORE")" = "$fh_before"
for fh_round in 1 2; do
  fh_un=$(FAKE_HOSTNAME=coord-host bash "$script" --uninstall 2>&1)
  if [ "$fh_round" = 1 ]; then fh_want=removed; else fh_want='not installed'; fi
  check "uninstall round $fh_round: fleet-health-daily $fh_want" grep -q "fleet-health-daily $fh_want" <<<"$fh_un"
done
check 'uninstall leaves no fleet-health-daily' test -z "$(fh_row)"

symlink_dir="$tmp/dotfiles-link"
ln -sfn "$root" "$symlink_dir"
canonical_root=$(cd "$root" && pwd -P)
printf '%s\n' \
  "DOTFILES_DIR=$symlink_dir" \
  "FLEET_WATCH_CONFIG=$FLEET_WATCH_CONFIG" \
  "FLEET_WATCH_STATE=$FLEET_WATCH_STATE" \
  "FLEET_WATCH_PRECHECK_LOG=$FLEET_WATCH_PRECHECK_LOG" \
  >"$FLEET_AUTOMATIONS_ENV"
rm -f "$FAKE_ORCA_STORE"
bash "$script" --install >/dev/null 2>&1
link_repo=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a.get("name") == "fleet-watch":
        print(a.get("repo") or "")
        break
')
[ "$link_repo" = "path:$canonical_root" ] && check 'repo path uses canonical dotfiles' true || check 'repo path uses canonical dotfiles' false

rm -f "$FAKE_ORCA_STORE"
FAKE_ORCA_REPOS="[{\"id\":\"repo-1\",\"path\":\"$symlink_dir\"}]" bash "$script" --install >/dev/null 2>&1 || true
id_repo=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
print(next((a.get("repo") or "") for a in d["automations"] if a.get("name") == "fleet-watch"))
')
[ "$id_repo" = "id:repo-1" ] && check 'repo registered under a symlink is selected by id' true || check "repo registered under a symlink is selected by id ($id_repo)" false

mkdir -p "$HOME/.claude/state"
printf '%s\n' '{"runs":[{"id":"run_live","terminal":"term_live","waiter_pattern":"check"}]}' > "$HOME/.claude/state/fleet-watch-elon.json"
printf '%s\n' "DOTFILES_DIR=$DOTFILES_DIR" "FLEET_WATCH_STATE=$FLEET_WATCH_STATE" >"$FLEET_AUTOMATIONS_ENV"
rm -f "$FAKE_ORCA_STORE"
env -u FLEET_WATCH_CONFIG bash "$script" --install >/dev/null 2>&1
coord_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a.get("name") == "fleet-watch":
        print((a.get("precheck") or {}).get("command") or "")
')
echo "$coord_pc" | grep -q '/.claude/state/fleet-watch-elon.json' && check 'unset config uses the coordinator file' true || check 'unset config uses the coordinator file' false
printf '%s\n' '{"runs":[]}' > "$HOME/.claude/state/fleet-watch-elon.json"
rm -f "$FAKE_ORCA_STORE"
env -u FLEET_WATCH_CONFIG bash "$script" --install >/dev/null 2>&1
stub_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a.get("name") == "fleet-watch":
        print((a.get("precheck") or {}).get("command") or "")
')
echo "$stub_pc" | grep -q '/.claude/state/fleet-watch-elon.json' && check 'empty coordinator file still passes the coordinator path' true || check 'empty coordinator file still passes the coordinator path' false
echo "$stub_pc" | grep -q '/.config/fleet-watch/config.json' && check 'empty coordinator file does not fall back to the stub' false || check 'empty coordinator file does not fall back to the stub' true
printf '%s\n' \
  "DOTFILES_DIR=$DOTFILES_DIR" \
  "FLEET_WATCH_CONFIG=$FLEET_WATCH_CONFIG" \
  "FLEET_WATCH_STATE=$FLEET_WATCH_STATE" \
  "FLEET_WATCH_PRECHECK_LOG=$FLEET_WATCH_PRECHECK_LOG" \
  >"$FLEET_AUTOMATIONS_ENV"

shim_home="$tmp/shim-home"
mkdir -p "$shim_home/.asdf/shims" "$tmp/py-bin"
: >"$shim_home/.asdf/shims/node"
chmod +x "$shim_home/.asdf/shims/node"
cat >"$tmp/py-bin/python3" <<EOS
#!/bin/sh
exec "$python3_bin" "\$@"
EOS
chmod +x "$tmp/py-bin/python3"
rm -f "$FAKE_ORCA_STORE"
env -u ASDF_DATA_DIR HOME="$shim_home" PATH="$tmp/py-bin:$PATH" AGENT_STATE_DIR="$HOME/agent-state" \
  bash "$script" --install >/dev/null
shim_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a.get("name") == "fleet-watch":
        print((a.get("precheck") or {}).get("command") or "")
')
printf '%s\n' "$shim_pc" | grep -F "$shim_home/.asdf/shims" >/dev/null \
  && check 'automation PATH includes asdf shims when that directory exists' true \
  || check 'automation PATH includes asdf shims when that directory exists' false
if [ -d /usr/sbin ]; then
  printf '%s\n' "$shim_pc" | grep -F '/usr/sbin' >/dev/null \
    && check 'automation PATH includes /usr/sbin when that directory exists' true \
    || check 'automation PATH includes /usr/sbin when that directory exists' false
fi
plain_home="$tmp/plain-home"
mkdir -p "$plain_home"
rm -f "$FAKE_ORCA_STORE"
env -u ASDF_DATA_DIR HOME="$plain_home" PATH="$tmp/py-bin:$PATH" AGENT_STATE_DIR="$HOME/agent-state" \
  bash "$script" --install >/dev/null
plain_pc=$(python3 -c '
import json, os
d=json.load(open(os.environ["FAKE_ORCA_STORE"]))
for a in d["automations"]:
    if a.get("name") == "fleet-watch":
        print((a.get("precheck") or {}).get("command") or "")
')
printf '%s\n' "$plain_pc" | grep -F '.asdf/shims' >/dev/null \
  && check 'automation PATH omits asdf shims when the directory is absent' false \
  || check 'automation PATH omits asdf shims when the directory is absent' true
grep -q 'automation_tool_path' "$root/script/install-fleet-automations.sh" \
  && grep -q 'automation_tool_path' "$root/script/worker-startup.sh" \
  && check 'installer and worker-startup share automation_tool_path' true \
  || check 'installer and worker-startup share automation_tool_path' false

fake_wt="$tmp/fake-worktree/script"
mkdir -p "$fake_wt/lib" "$HOME/dotfiles/script"
cp "$script" "$fake_wt/install-fleet-automations.sh"
cp "$root/script/lib/automation-path.sh" "$fake_wt/lib/automation-path.sh"
cp "$root/script/lib/app-path.sh" "$fake_wt/lib/app-path.sh"
touch "$HOME/dotfiles/script/fleet-watch.py"
cp "$root/script/host-telemetry.sh" "$HOME/dotfiles/script/host-telemetry.sh"
canonical_home_dotfiles=$(cd "$HOME/dotfiles" && pwd -P)
unset DOTFILES_DIR
rm -f "$FLEET_AUTOMATIONS_ENV" "$FAKE_ORCA_STORE"
wt_install_ok=0
bash "$fake_wt/install-fleet-automations.sh" --install >/dev/null 2>&1 && wt_install_ok=1
check 'worktree copy install succeeds with HOME/dotfiles' test "$wt_install_ok" -eq 1
wt_cmds_ok=0
if [ -f "$FAKE_ORCA_STORE" ]; then
  if CANON_HOME_DOTFILES="$canonical_home_dotfiles" FAKE_WT="$fake_wt" python3 - <<'PY'
import json, os, sys
d = json.load(open(os.environ["FAKE_ORCA_STORE"]))
autos = d.get("automations", [])
if len(autos) != 11:
    sys.exit(1)
want = os.environ["CANON_HOME_DOTFILES"]
bad = os.environ["FAKE_WT"]
for a in autos:
    cmd = (a.get("precheck") or {}).get("command") or ""
    repo = a.get("repo") or ""
    if want not in cmd or bad in cmd or repo != f"path:{want}":
        sys.exit(1)
PY
  then
    wt_cmds_ok=1
  fi
fi
check 'worktree copy precheck commands reference HOME/dotfiles not worktree' test "$wt_cmds_ok" -eq 1

rm -rf "$HOME/dotfiles"
missing_rc=0
missing_out=$(bash "$fake_wt/install-fleet-automations.sh" --install 2>&1) || missing_rc=$?
check 'missing HOME/dotfiles exits non-zero' test "$missing_rc" -ne 0
missing_lines=$(printf '%s\n' "$missing_out" | awk 'NF { c++ } END { print c+0 }')
check 'missing HOME/dotfiles prints one line reason' test "$missing_lines" -eq 1

# #2406: a Linux host with no Orca gets a systemd user timer for the git only branch prune.
linux_install() { env -u ORCA_CLI_COMMAND -u XDG_CONFIG_HOME FLEET_ORCA_APP_BIN="$tmp/no-orca-app" HOME="$tmp/linux-home" PATH="$tmp/linux-bin:/usr/bin:/bin" DOTFILES_DIR="$root" bash "$script" "$@" 2>&1; }
units=$tmp/linux-home/.config/systemd/user
mkdir -p "$tmp/linux-home"; : > "$tmp/systemctl.log"
lin_dry=$(linux_install --dry-run --install)
check 'linux dry run names the prune timer and writes nothing' bash -c 'printf "%s" "$1" | grep -q "would install dotfiles-prune-merged.timer" && [ ! -e "$2" ] && [ ! -s "$3" ]' _ "$lin_dry" "$units" "$tmp/systemctl.log"
lin_out=$(linux_install --install)
check 'linux install writes a service that applies the prune' grep -q 'ExecStart=.*script/prune-merged-branches.sh --apply' "$units/dotfiles-prune-merged.service"
check 'linux install writes a daily timer' grep -q '^OnCalendar=' "$units/dotfiles-prune-merged.timer"
check 'linux install enables the timer' grep -q -- '--user enable --now dotfiles-prune-merged.timer' "$tmp/systemctl.log"
linux_install --uninstall >/dev/null
check 'linux uninstall removes the timer files' test ! -e "$units/dotfiles-prune-merged.timer" -a ! -e "$units/dotfiles-prune-merged.service"

# #2591: managed disk timers.
weekly=dotfiles-weekly-cache-clean
daily=dotfiles-linux-daily-disk-round
rm -rf "$units"; mkdir -p "$units"
check 'linux status reports both timers missing' bash -c 'grep -qx "$2.timer: missing" <<<"$1" && grep -qx "$3.timer: missing" <<<"$1"' _ "$(linux_install --status)" "$weekly" "$daily"
dry_out=$(linux_install --dry-run --install)
check 'linux dry run names both disk timers and writes nothing' bash -c 'grep -q "would install $2.timer" <<<"$1" && grep -q "would install $3.timer" <<<"$1" && [ -z "$(ls -A "$4")" ]' _ "$dry_out" "$weekly" "$daily" "$units"
# A hand installed weekly unit: no marker, but it runs the same script.
printf '[Service]\nExecStart=%%h/dotfiles/script/weekly-cache-clean.sh --apply\n' >"$units/$weekly.service"
printf '[Timer]\nOnCalendar=weekly\n' >"$units/$weekly.timer"
linux_install --install >/dev/null
check 'hand installed weekly unit is replaced by the rendered one' grep -qx "ExecStart=/usr/bin/env bash $root/script/weekly-cache-clean.sh --apply" "$units/$weekly.service"
check 'daily round service applies' grep -qx "ExecStart=/usr/bin/env bash $root/script/linux-daily-disk-round.sh --apply" "$units/$daily.service"
check 'no placeholder is left' bash -c '! grep -rq "@DOTFILES_DIR@" "$1"' _ "$units"
before=$(cat "$units/$weekly".* "$units/$daily".*)
linux_install --install >/dev/null
check 'second install renders the same units' test "$before" = "$(cat "$units/$weekly".* "$units/$daily".*)"
check 'no duplicate disk units' test "$(find "$units" -name '*disk*' -o -name '*cache-clean*' | wc -l | tr -d ' ')" = 4
check 'linux status reports both timers installed' bash -c 'grep -qx "$2.timer: installed" <<<"$1" && grep -qx "$3.timer: installed" <<<"$1"' _ "$(linux_install --status)" "$weekly" "$daily"
echo '# drift' >>"$units/$daily.timer"
check 'linux status reports an outdated unit' grep -qx "$daily.timer: outdated" <<<"$(linux_install --status)"
printf '[Service]\nExecStart=/usr/bin/true\n' >"$units/$weekly.service"
printf '[Timer]\nOnCalendar=weekly\n' >"$units/$weekly.timer"
refuse_rc=0
refuse_out=$(linux_install --install) || refuse_rc=$?
check 'unmanaged unit is refused with a failure' bash -c '[ "$1" -ne 0 ] && grep -q "refused $3" <<<"$2"' _ "$refuse_rc" "$refuse_out" "$weekly"

# #3081: macOS OS-native LaunchAgents for tiered fleet health (coordinator vs backup vs spoke), dry-run safe.
mac_home="$tmp/mac-health-home"
mkdir -p "$mac_home/agent-state" "$mac_home/.config/fleet-watch"
printf 'coordinator coord-mac\nbackup backup-mac\n' > "$mac_home/agent-state/coordinator.conf"
printf 'DOTFILES_DIR=%s\n' "$root" > "$mac_home/.config/fleet-watch/automations.env"
mac_lctl_log="$tmp/mac-launchctl.log"
: > "$mac_lctl_log"
cat > "$tmp/bin/mac-launchctl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$mac_lctl_log"
exit 0
EOS
chmod +x "$tmp/bin/mac-launchctl"
mac_run() {
  local host=$1; shift
  FAKE_HOSTNAME="$host" FAKE_ORCA_STORE="$tmp/mac-orca.json" \
    HOME="$mac_home" PATH="$tmp/mac-bin:$tmp/bin:$PATH" \
    AGENT_STATE_DIR="$mac_home/agent-state" \
    FLEET_AUTOMATIONS_ENV="$mac_home/.config/fleet-watch/automations.env" \
    FLEET_AUTOMATIONS_LAUNCHCTL="$tmp/bin/mac-launchctl" \
    bash "$script" "$@" 2>&1
}
mac_dry=$(mac_run coord-mac --dry-run --install)
check 'mac coordinator dry-run lists fast/medium/deep LaunchAgents' bash -c 'grep -q "fleet-health-fast.plist" <<<"$1" && grep -q "fleet-health-medium.plist" <<<"$1" && grep -q "fleet-health-deep.plist" <<<"$1"' _ "$mac_dry"
check 'mac coordinator dry-run writes no plists and calls no launchctl' bash -c '[ ! -d "$1/Library/LaunchAgents" ] && [ ! -s "$2" ]' _ "$mac_home" "$mac_lctl_log"
mac_run coord-mac --install >/dev/null
check 'mac coordinator installs fast/medium/deep plists' bash -c '[ -f "$1/Library/LaunchAgents/com.dotfiles.fleet-health-fast.plist" ] && [ -f "$1/Library/LaunchAgents/com.dotfiles.fleet-health-medium.plist" ] && [ -f "$1/Library/LaunchAgents/com.dotfiles.fleet-health-deep.plist" ]' _ "$mac_home"
check 'mac coordinator disables overlapping Orca fleet-health-daily' python3 - "$tmp/mac-orca.json" <<'PY'
import json, sys
row = next(a for a in json.load(open(sys.argv[1]))["automations"] if a["name"] == "fleet-health-daily")
assert row["enabled"] is False, row
PY
check 'mac coordinator plists have expected schedules' python3 - "$mac_home/Library/LaunchAgents" <<'PY'
import os, plistlib, sys
d = sys.argv[1]
fast = plistlib.load(open(os.path.join(d, "com.dotfiles.fleet-health-fast.plist"), "rb"))
med = plistlib.load(open(os.path.join(d, "com.dotfiles.fleet-health-medium.plist"), "rb"))
deep = plistlib.load(open(os.path.join(d, "com.dotfiles.fleet-health-deep.plist"), "rb"))
assert fast["StartInterval"] == 300 and "--tier" in fast["ProgramArguments"] and "fast" in fast["ProgramArguments"]
assert med["StartInterval"] == 3600 and "--auto-heal" in med["ProgramArguments"]
assert deep["StartCalendarInterval"] == {"Hour": 4, "Minute": 0} and "--auto-heal" in deep["ProgramArguments"]
PY
backup_dry=$(mac_run backup-mac --dry-run --install)
check 'mac backup dry-run lists coordinator-watch LaunchAgent' grep -q 'coordinator-watch.plist' <<<"$backup_dry"
mac_run backup-mac --install >/dev/null
check 'mac backup installs coordinator-watch and removes coordinator plists' bash -c '[ -f "$1/Library/LaunchAgents/com.dotfiles.coordinator-watch.plist" ] && [ ! -f "$1/Library/LaunchAgents/com.dotfiles.fleet-health-fast.plist" ]' _ "$mac_home"
check 'mac backup coordinator-watch targets coordinator' python3 - "$mac_home/Library/LaunchAgents/com.dotfiles.coordinator-watch.plist" <<'PY'
import plistlib, sys
doc = plistlib.load(open(sys.argv[1], "rb"))
assert doc["StartInterval"] == 300
assert doc["EnvironmentVariables"]["FLEET_HEALTH_HOSTS"] == "coord-mac"
PY
mac_status=$(mac_run backup-mac --status)
check 'mac status reports coordinator-watch installed' grep -qx 'com.dotfiles.coordinator-watch: installed' <<<"$mac_status"
# Non-backup spoke Mac must NOT install coordinator-watch and removes any stale copy.
spoke_dry=$(mac_run spoke-mac --dry-run --install)
check 'mac non-backup spoke dry-run does not install coordinator-watch' bash -c '! grep -q "would install.*coordinator-watch" <<<"$1"' _ "$spoke_dry"
mac_run spoke-mac --install >/dev/null
check 'mac non-backup spoke removes stale coordinator-watch and installs no health plists' bash -c '[ ! -f "$1/Library/LaunchAgents/com.dotfiles.coordinator-watch.plist" ] && [ ! -f "$1/Library/LaunchAgents/com.dotfiles.fleet-health-fast.plist" ]' _ "$mac_home"
mac_run backup-mac --install >/dev/null
mac_run backup-mac --uninstall >/dev/null
check 'mac uninstall removes coordinator-watch plist' test ! -f "$mac_home/Library/LaunchAgents/com.dotfiles.coordinator-watch.plist"
# A failing launchctl bootstrap exits non-zero, does not claim installed, and keeps Orca fleet-health-daily enabled.
cat > "$tmp/bin/mac-launchctl-fail" <<'EOS'
#!/usr/bin/env bash
[ "$1" = bootstrap ] && exit 1
exit 0
EOS
chmod +x "$tmp/bin/mac-launchctl-fail"
mac_fail_rc=0
mac_fail_out=$(FAKE_HOSTNAME=coord-mac FAKE_ORCA_STORE="$tmp/mac-orca-fail.json" \
  HOME="$mac_home" PATH="$tmp/mac-bin:$tmp/bin:$PATH" \
  AGENT_STATE_DIR="$mac_home/agent-state" \
  FLEET_AUTOMATIONS_ENV="$mac_home/.config/fleet-watch/automations.env" \
  FLEET_AUTOMATIONS_LAUNCHCTL="$tmp/bin/mac-launchctl-fail" \
  bash "$script" --install 2>&1) || mac_fail_rc=$?
check 'mac coordinator failing launchctl bootstrap exits non-zero' test "$mac_fail_rc" -ne 0
check 'mac coordinator failing launchctl bootstrap does not claim installed' bash -c '! grep -q "fleet-health-deep installed" <<<"$1" && grep -q "failed to bootstrap" <<<"$1"' _ "$mac_fail_out"
check 'mac coordinator failing launchctl bootstrap keeps Orca fleet-health-daily enabled' python3 - "$tmp/mac-orca-fail.json" <<'PY'
import json, sys
row = next(a for a in json.load(open(sys.argv[1]))["automations"] if a["name"] == "fleet-health-daily")
assert row["enabled"] is True, row
PY
check 'unmanaged unit is left as it was' grep -qx 'ExecStart=/usr/bin/true' "$units/$weekly.service"
check 'status names the unmanaged unit' grep -qx "$weekly.timer: unmanaged" <<<"$(linux_install --status)"
linux_install --uninstall >/dev/null
check 'uninstall keeps the unmanaged unit and removes ours' test -f "$units/$weekly.timer" -a ! -e "$units/$daily.timer"
# #2836: a headless Orca host also runs wrap-up twice a day; a host with no Orca CLI does not.
wrap=dotfiles-wrap-up
rm -rf "$units"
linux_install --install >/dev/null
check 'no wrap-up timer without an Orca CLI' test ! -e "$units/$wrap.timer"
mkdir -p "$tmp/linux-home/.orca/cli/bin"
printf '#!/bin/sh\n' >"$tmp/linux-home/.orca/cli/bin/orca"; chmod +x "$tmp/linux-home/.orca/cli/bin/orca"
linux_install --install >/dev/null
check 'wrap-up service runs the daily round' grep -qx "ExecStart=/usr/bin/env bash $root/script/wrap-up.sh --daily" "$units/$wrap.service"
check 'wrap-up timer fires at 10:00 and 22:00 Taipei' grep -qx 'OnCalendar=\*-\*-\* 10,22:00:00 Asia/Taipei' "$units/$wrap.timer"
check 'linux status reports the wrap-up timer' grep -qx "$wrap.timer: installed" <<<"$(linux_install --status)"
linux_install --uninstall >/dev/null
check 'linux uninstall removes the wrap-up timer' test ! -e "$units/$wrap.timer" -a ! -e "$units/$wrap.service"
rm -rf "$units" "$tmp/linux-home/.orca/cli"
printf '#!/bin/sh\ncase "$*" in *daily-disk-round*) exit 1 ;; esac\n' >"$tmp/linux-bin/systemctl"
fail_rc=0
fail_out=$(linux_install --install) || fail_rc=$?
check 'a failing systemctl fails that timer only and claims nothing for it' bash -c '[ "$1" -ne 0 ] && grep -q "failed to install $3.timer" <<<"$2" && ! grep -q "$3.timer installed" <<<"$2" && grep -q "$4.timer installed" <<<"$2"' _ "$fail_rc" "$fail_out" "$daily" "$weekly"

# #3080: host-telemetry Linux systemd user timer and macOS LaunchAgent (dry-run, install, status, uninstall).
printf '#!/bin/sh\necho "$*" >> "%s/systemctl.log"\n' "$tmp" > "$tmp/linux-bin/systemctl"
chmod +x "$tmp/linux-bin/systemctl"
check 'linux dry run names host-telemetry timer' bash -c 'grep -q "would install dotfiles-host-telemetry.timer" <<<"$1"' _ "$lin_dry"
rm -rf "$units"; mkdir -p "$units"; : > "$tmp/systemctl.log"
linux_install --install >/dev/null || true
check 'linux install writes host-telemetry service' grep -q 'script/host-telemetry.sh' "$units/dotfiles-host-telemetry.service"
check 'linux install writes host-telemetry 5min timer' grep -q 'OnUnitActiveSec=5min' "$units/dotfiles-host-telemetry.timer"
check 'linux status reports host-telemetry timer installed' bash -c 'grep -qx "dotfiles-host-telemetry.timer: installed" <<<"$(cat)"' < <(linux_install --status)
linux_install --uninstall >/dev/null || true
check 'linux uninstall removes host-telemetry timer files' test ! -e "$units/dotfiles-host-telemetry.timer" -a ! -e "$units/dotfiles-host-telemetry.service"

# Negative path: failing systemctl must return non-zero and must not claim host-telemetry timer installed.
rm -rf "$units"; mkdir -p "$units"
printf '#!/bin/sh\ncase "$*" in *enable*dotfiles-host-telemetry*) exit 1 ;; esac\n' >"$tmp/linux-bin/systemctl"
chmod +x "$tmp/linux-bin/systemctl"
tele_fail_rc=0
tele_fail_out=$(linux_install --install) || tele_fail_rc=$?
check 'linux failing systemctl returns non-zero and does not claim installed' \
  bash -c '[ "$1" -ne 0 ] && ! grep -q "dotfiles-host-telemetry.timer installed" <<<"$2" && grep -q "failed to enable dotfiles-host-telemetry.timer" <<<"$2"' _ "$tele_fail_rc" "$tele_fail_out"

# Negative path: unmanaged host-telemetry unit must be refused, left untouched, reported unmanaged, and kept on uninstall.
rm -rf "$units"; mkdir -p "$units"
printf '#!/bin/sh\nexit 0\n' >"$tmp/linux-bin/systemctl"
chmod +x "$tmp/linux-bin/systemctl"
printf '[Service]\nExecStart=/usr/bin/true\n' >"$units/dotfiles-host-telemetry.service"
printf '[Timer]\nOnBootSec=10min\n' >"$units/dotfiles-host-telemetry.timer"
tele_un_rc=0
tele_un_out=$(linux_install --install) || tele_un_rc=$?
check 'linux unmanaged host-telemetry unit is refused with non-zero exit' \
  bash -c '[ "$1" -ne 0 ] && grep -q "refused dotfiles-host-telemetry" <<<"$2"' _ "$tele_un_rc" "$tele_un_out"
check 'linux unmanaged host-telemetry unit is left untouched' grep -qx 'ExecStart=/usr/bin/true' "$units/dotfiles-host-telemetry.service"
check 'linux status reports unmanaged host-telemetry unit' grep -qx 'dotfiles-host-telemetry.timer: unmanaged' < <(linux_install --status)
tele_unrm_rc=0
linux_install --uninstall >/dev/null 2>&1 || tele_unrm_rc=$?
check 'linux uninstall refuses to delete unmanaged host-telemetry unit' \
  bash -c '[ "$1" -ne 0 ] && [ -f "$2/dotfiles-host-telemetry.service" ]' _ "$tele_unrm_rc" "$units"

# Negative path: failing daemon-reload must also return non-zero and not claim installed.
rm -rf "$units"; mkdir -p "$units"
printf '#!/bin/sh\ncase "$*" in *daemon-reload*) exit 1 ;; esac\n' >"$tmp/linux-bin/systemctl"
chmod +x "$tmp/linux-bin/systemctl"
tele_rl_rc=0
tele_rl_out=$(linux_install --install) || tele_rl_rc=$?
check 'linux failing daemon-reload returns non-zero and does not claim installed' \
  bash -c '[ "$1" -ne 0 ] && ! grep -q "dotfiles-host-telemetry.timer installed" <<<"$2"' _ "$tele_rl_rc" "$tele_rl_out"

if [ "$(uname -s)" = Darwin ]; then
  mac_home="$tmp/mac-tele-home"
  mac_launchctl_log="$tmp/mac-launchctl.log"
  mac_launchctl="$tmp/mac-bin/launchctl"
  cat >"$mac_launchctl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$mac_launchctl_log"
exit 0
EOS
  chmod +x "$mac_launchctl"
  mkdir -p "$mac_home"
  : > "$mac_launchctl_log"
  mac_dry=$(env -u ORCA_CLI_COMMAND FLEET_ORCA_APP_BIN="$tmp/no-orca-app" FLEET_TELEMETRY_LAUNCHCTL="$mac_launchctl" \
    HOME="$mac_home" PATH="$tmp/mac-bin:/usr/bin:/bin" DOTFILES_DIR="$root" bash "$script" --dry-run --install 2>&1)
  check 'macOS dry-run names com.dotfiles.host-telemetry.plist with StartInterval=300' \
    bash -c 'grep -q "would install com.dotfiles.host-telemetry.plist" <<<"$1" && grep -q "StartInterval=300" <<<"$1"' _ "$mac_dry"
  check 'macOS dry-run writes no plist and runs no launchctl' \
    test ! -e "$mac_home/Library/LaunchAgents/com.dotfiles.host-telemetry.plist" -a ! -s "$mac_launchctl_log"
  env -u ORCA_CLI_COMMAND FLEET_ORCA_APP_BIN="$tmp/no-orca-app" FLEET_TELEMETRY_LAUNCHCTL="$mac_launchctl" \
    HOME="$mac_home" PATH="$tmp/mac-bin:/usr/bin:/bin" DOTFILES_DIR="$root" bash "$script" --install >/dev/null 2>&1
  mac_plist="$mac_home/Library/LaunchAgents/com.dotfiles.host-telemetry.plist"
  check 'macOS install writes valid plist with StartInterval=300' \
    python3 -c 'import plistlib,sys; d=plistlib.load(open(sys.argv[1],"rb")); assert d["Label"]=="com.dotfiles.host-telemetry" and d["StartInterval"]==300 and d["RunAtLoad"] is True' "$mac_plist"
  check 'macOS install calls launchctl bootstrap gui/<uid>' grep -q "^bootstrap gui/$(id -u) $mac_plist$" "$mac_launchctl_log"
  mac_stat=$(env -u ORCA_CLI_COMMAND FLEET_ORCA_APP_BIN="$tmp/no-orca-app" FLEET_TELEMETRY_LAUNCHCTL="$mac_launchctl" \
    HOME="$mac_home" PATH="$tmp/mac-bin:/usr/bin:/bin" DOTFILES_DIR="$root" bash "$script" --status 2>&1)
  check 'macOS status reports host-telemetry plist installed' bash -c 'grep -qx "com.dotfiles.host-telemetry.plist: installed" <<<"$1"' _ "$mac_stat"
  env -u ORCA_CLI_COMMAND FLEET_ORCA_APP_BIN="$tmp/no-orca-app" FLEET_TELEMETRY_LAUNCHCTL="$mac_launchctl" \
    HOME="$mac_home" PATH="$tmp/mac-bin:/usr/bin:/bin" DOTFILES_DIR="$root" bash "$script" --uninstall >/dev/null 2>&1
  check 'macOS uninstall removes host-telemetry plist' test ! -e "$mac_plist"
  check 'macOS uninstall calls launchctl bootout gui/<uid>' grep -q "^bootout gui/$(id -u)/com.dotfiles.host-telemetry$" "$mac_launchctl_log"

  # Negative path: failing launchctl bootstrap must return non-zero and must not claim plist installed.
  mac_fail_launchctl="$tmp/mac-bin/launchctl-fail"
  cat >"$mac_fail_launchctl" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  bootstrap) exit 1 ;;
  *) exit 0 ;;
esac
EOS
  chmod +x "$mac_fail_launchctl"
  mac_fail_rc=0
  mac_fail_out=$(env -u ORCA_CLI_COMMAND FLEET_ORCA_APP_BIN="$tmp/no-orca-app" FLEET_TELEMETRY_LAUNCHCTL="$mac_fail_launchctl" \
    HOME="$mac_home" PATH="$tmp/mac-bin:/usr/bin:/bin" DOTFILES_DIR="$root" bash "$script" --install 2>&1) || mac_fail_rc=$?
  check 'macOS failing launchctl bootstrap returns non-zero and does not claim installed' \
    bash -c '[ "$1" -ne 0 ] && ! grep -q "com.dotfiles.host-telemetry.plist installed" <<<"$2" && grep -q "failed to bootstrap com.dotfiles.host-telemetry.plist" <<<"$2"' _ "$mac_fail_rc" "$mac_fail_out"
fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
