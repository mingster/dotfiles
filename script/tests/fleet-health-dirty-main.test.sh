#!/usr/bin/env bash
# fleet-health-check.sh escalates a main checkout still dirty after repair to P1 (#3156).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
script="$root/script/fleet-health-check.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$tmp/host-home" "$tmp/bin" "$tmp/out"

# Real main checkout + bare origin (probed via fake SSH so host_readiness is OS-independent on macOS and Linux).
origin="$tmp/origin.git"
repo="$tmp/main-app"
git init -q --bare "$origin"
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
echo 'clean' >"$repo/app.txt"
git -C "$repo" add app.txt
git -C "$repo" commit -qm initial
git -C "$repo" remote add origin "$origin"
git -C "$repo" push -q -u origin main

cat >"$tmp/fleet.json" <<JSON
{"hosts":["testbox"],"repos":["$repo"]}
JSON

# Minimal stub binaries for medium-tier probe (node, bun, orca).
cat >"$tmp/bin/node" <<'SH'
#!/usr/bin/env bash
echo "v22.0.0"
SH
cat >"$tmp/bin/bun" <<'SH'
#!/usr/bin/env bash
echo "1.2.0"
SH
cat >"$tmp/bin/orca" <<'SH'
#!/usr/bin/env bash
echo "0.9.0"
SH
chmod +x "$tmp/bin/node" "$tmp/bin/bun" "$tmp/bin/orca"

# Minimal fake dotfiles tree so check-fleet-host.sh and check-stale-worktrees.sh are isolated from host OS state.
fake_dots="$tmp/dots"
mkdir -p "$fake_dots/script/lib"
cat >"$fake_dots/script/check-fleet-host.sh" <<'SH'
#!/usr/bin/env bash
echo "fleet-host-check: ok"
SH
cat >"$fake_dots/script/check-stale-worktrees.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$fake_dots/script/check-fleet-host.sh" "$fake_dots/script/check-stale-worktrees.sh"

# Fake SSH wrapper that runs the real probe locally with isolated HOME and fake dotfiles.
cat >"$tmp/ssh" <<SH
#!/usr/bin/env bash
remote=\${*: -1}
HOME="$tmp/host-home" \
FLEET_HEALTH_DOTFILES="$fake_dots" \
FLEET_HEALTH_PATH="$tmp/bin:$(dirname "$(command -v git)"):$(dirname "$(command -v python3)"):/usr/bin:/bin" \
  bash -c "\$remote"
SH
chmod +x "$tmp/ssh"

# Two fake fleet-pull repair scripts: one leaves repo dirty (e.g. held open / collision), one cleans it.
cat >"$tmp/repair-fail.sh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$REPAIR_LOG"
echo "fail testbox main-app (held open by another process)"
exit 1
SH
cat >"$tmp/repair-ok.sh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$REPAIR_LOG"
git -C "$TARGET_REPO" checkout -f main >/dev/null 2>&1
git -C "$TARGET_REPO" reset --hard origin/main >/dev/null 2>&1
rm -f "$TARGET_REPO/dirty.txt"
exit 0
SH
chmod +x "$tmp/repair-fail.sh" "$tmp/repair-ok.sh"

pass=0 fail_n=0
ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $*" >&2; fail_n=$((fail_n + 1)); }

run_hc() {
  local repair_script=$1 state_file=$2
  shift 2
  set +e
  FLEET_HEALTH_LOCAL_HOST=coord \
  FLEET_HEALTH_HOSTS=testbox \
  FLEET_HEALTH_SSH="$tmp/ssh" \
  FLEET_HEALTH_CONFIG="$tmp/fleet.json" \
  FLEET_HEALTH_FLEET_PULL="$repair_script" \
  REPAIR_LOG="$tmp/repair.log" \
  TARGET_REPO="$repo" \
  bash "$script" --tier medium --out-dir "$tmp/out" --state "$state_file" "$@" >"$tmp/stdout" 2>"$tmp/stderr"
  hc_rc=$?
  set -e
}

# Dirty the main checkout.
echo 'dirty-work' >"$repo/dirty.txt"

# 1. Read-only check (without --auto-heal): dirty main checkout stays P2 and exits 0.
: >"$tmp/repair.log"
run_hc "$tmp/repair-fail.sh" "$tmp/state1.json" --json
[ "$hc_rc" = 0 ] && python3 - "$tmp/out/fleet-health-medium.json" <<'PY' \
  && ok || bad "read-only dirty main must be P2/exit 0 (rc=$hc_rc, out=$(cat "$tmp/stdout"), err=$(cat "$tmp/stderr"))"
import json, sys
r = json.load(open(sys.argv[1]))
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "P2" and "dirty" in chk["detail"], chk
PY

# 2. --auto-heal when repair fails and main checkout remains dirty -> escalates to P1, exit 1.
: >"$tmp/repair.log"
run_hc "$tmp/repair-fail.sh" "$tmp/state2.json" --auto-heal --check
[ "$hc_rc" = 1 ] && grep -Fq -- '--host testbox' "$tmp/repair.log" \
  && grep -Fq 'P1 testbox repo_hygiene:' "$tmp/stdout" \
  && grep -Fq 'still dirty after repair' "$tmp/stdout" \
  && python3 - "$tmp/out/fleet-health-medium.json" <<'PY' \
  && ok || bad "still dirty after repair must escalate to P1 (rc=$hc_rc, out=$(cat "$tmp/stdout"), err=$(cat "$tmp/stderr"))"
import json, sys
r = json.load(open(sys.argv[1]))
assert r["status"] == "degraded", r["status"]
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "P1" and "still dirty after repair" in chk["detail"], chk
assert any(h["check"] == "repo_hygiene" and h["status"] == "failed" for h in r["heals"]), r["heals"]
PY

# 3. Second --auto-heal on the same state ledger: 1-attempt cap prevents retry, still escalates to P1.
: >"$tmp/repair.log"
run_hc "$tmp/repair-fail.sh" "$tmp/state2.json" --auto-heal --check
[ "$hc_rc" = 1 ] && [ ! -s "$tmp/repair.log" ] \
  && grep -Fq 'P1 testbox repo_hygiene:' "$tmp/stdout" \
  && grep -Fq 'repair previously attempted' "$tmp/stdout" \
  && python3 - "$tmp/out/fleet-health-medium.json" <<'PY' \
  && ok || bad "second run after prior failed repair must not loop and must stay P1 (rc=$hc_rc, out=$(cat "$tmp/stdout"))"
import json, sys
r = json.load(open(sys.argv[1]))
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "P1", chk
assert any(h["check"] == "repo_hygiene" and h["status"] == "escalate" for h in r["heals"]), r["heals"]
PY

# 4. --auto-heal when repair succeeds and cleans main checkout -> ok, exit 0, heal status=healed.
: >"$tmp/repair.log"
run_hc "$tmp/repair-ok.sh" "$tmp/state4.json" --auto-heal --json
[ "$hc_rc" = 0 ] && grep -Fq -- '--host testbox' "$tmp/repair.log" \
  && python3 - "$tmp/out/fleet-health-medium.json" <<'PY' \
  && ok || bad "repaired dirty main must be ok/exit 0 (rc=$hc_rc, out=$(cat "$tmp/stdout"), err=$(cat "$tmp/stderr"))"
import json, sys
r = json.load(open(sys.argv[1]))
assert r["status"] == "healthy", r["status"]
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "ok", chk
assert any(h["check"] == "repo_hygiene" and h["status"] == "healed" for h in r["heals"]), r["heals"]
PY

echo "fleet-health-dirty-main: $pass passed, $fail_n failed"
[ "$fail_n" -eq 0 ]
