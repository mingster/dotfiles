#!/usr/bin/env bash
# Tests for fleet-health-check.sh dirty-main repair and P1 escalation (#3156).
# Portable across macOS and Linux CI (uses --tier medium and portable stubs; no macOS-only flags).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/git-identity.sh
. "$here/lib/git-identity.sh"

tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
use_test_git_identity "$tmp"

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

unset FLEET_HEALTH_CONFIG FLEET_PULL_CONFIG FLEET_HEALTH_DB_PROBE FLEET_HEALTH_TIMEOUT FLEET_HEALTH_PATH AGENT_STATE_DIR FLEET_HEALTH_HOSTS
export HOME="$tmp/home"
mkdir -p "$HOME" "$tmp/bin" "$tmp/out" "$tmp/dotfiles/script/lib"
cp "$root/script/fleet-health-check.sh" "$root/script/fleet-pull.sh" "$tmp/dotfiles/script/"
chmod +x "$tmp/dotfiles/script/fleet-health-check.sh" "$tmp/dotfiles/script/fleet-pull.sh"

# Portable stub binaries (real git/python3/jq/perl remain accessible via real_dirs)
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
stub node 'echo v22.0.0'
stub bun 'echo 1.2.0'
stub orca 'echo orca 1.0.0'
stub lsof_free 'printf "p99999\nn/dev/null\n"'
stub lsof_held 'printf "p99999\nn%s/README.md\n" "${HELD_REPO:?}"'

# Stub dotfiles helpers for check-fleet-host.sh and check-stale-worktrees.sh
cat >"$tmp/dotfiles/script/check-fleet-host.sh" <<'EOF'
#!/usr/bin/env bash
echo "fleet-host-check: ok"
EOF
cat >"$tmp/dotfiles/script/check-stale-worktrees.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$tmp/dotfiles/script/check-fleet-host.sh" "$tmp/dotfiles/script/check-stale-worktrees.sh"
cp "$root/script/lib/health-alert.py" "$tmp/dotfiles/script/lib/health-alert.py"

# Build a clean PATH that finds stubs first and real system tools (git, python3, jq, perl) on both macOS and Linux.
tool_dirs="$tmp/bin"
for t in git python3 jq perl bash; do
  p=$(command -v "$t" 2>/dev/null || true)
  if [ -n "$p" ]; then
    d=$(dirname "$p")
    case ":$tool_dirs:" in
      *":$d:"*) ;;
      *) tool_dirs="$tool_dirs:$d" ;;
    esac
  fi
done
tool_dirs="$tool_dirs:/usr/bin:/bin"

# Real local git repo + bare origin
bare="$tmp/origin.git"
repo="$tmp/app"
git init -q --bare -b main "$bare"
git init -q -b main "$repo"
git -C "$repo" remote add origin "$bare"
printf 'clean\n' >"$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" commit -qm init
git -C "$repo" push -q -u origin main

cfg="$tmp/fleet.json"
cat >"$cfg" <<EOF
{"hosts":[],"repos":["$repo"]}
EOF

run_health() { # <out_dir> <state_file> <extra_args...>
  local out_dir=$1 state_file=$2
  shift 2
  mkdir -p "$out_dir"
  FLEET_HEALTH_LOCAL_HOST=coord \
    FLEET_HEALTH_HOSTS=coord \
    FLEET_HEALTH_CONFIG="$cfg" \
    FLEET_HEALTH_DOTFILES="$tmp/dotfiles" \
    FLEET_HEALTH_PATH="$tool_dirs" \
    FLEET_PULL_RESCUE_DIR="$tmp/rescue" \
    SECRETS_GATE="$tmp/no-gate" \
    bash "$tmp/dotfiles/script/fleet-health-check.sh" --tier medium --json --out-dir "$out_dir" --state "$state_file" "$@"
}

# Dirty the main checkout
printf 'dirty-edit\n' >>"$repo/README.md"

# 1. Without --auto-heal: dirty main checkout stays P2 and exits 0.
set +e
out1=$(run_health "$tmp/out1" "$tmp/state1.json" 2>"$tmp/err1")
rc1=$?
set -e
if [ "$rc1" = 0 ] && python3 -c '
import json, sys
r = json.loads(sys.argv[1])
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "P2", chk
assert "dirty" in chk["detail"], chk
' "$out1"; then
  ok "1: without --auto-heal, dirty main stays P2 and exits 0"
else
  bad "1: without --auto-heal (rc=$rc1): $(cat "$tmp/err1") $out1"
fi

# 2. With --auto-heal and real fleet-pull.sh (checkout free): rescues and resets to clean main -> ok, exit 0.
set +e
out2=$(FLEET_PULL_LSOF="$tmp/bin/lsof_free" run_health "$tmp/out2" "$tmp/state2.json" --auto-heal 2>"$tmp/err2")
rc2=$?
set -e
if [ "$rc2" = 0 ] && [ -z "$(git -C "$repo" status --porcelain)" ] && python3 -c '
import json, sys
r = json.loads(sys.argv[1])
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "ok", chk
heals = [h for h in r.get("heals", []) if h["check"] == "repo_hygiene"]
assert heals and heals[0]["status"] == "healed", heals
' "$out2"; then
  ok "2: --auto-heal repairs dirty main via real fleet-pull.sh and confirms ok"
else
  bad "2: --auto-heal clean repair (rc=$rc2): $(cat "$tmp/err2") $out2"
fi

# 3. With --auto-heal when checkout remains dirty after repair (held open): escalates repo_hygiene to P1, exit 1.
printf 'still-dirty\n' >>"$repo/README.md"
set +e
out3=$(HELD_REPO="$repo" FLEET_PULL_LSOF="$tmp/bin/lsof_held" run_health "$tmp/out3" "$tmp/state3.json" --auto-heal 2>"$tmp/err3")
rc3=$?
set -e
if [ "$rc3" = 1 ] && python3 -c '
import json, sys
r = json.loads(sys.argv[1])
assert r["status"] == "degraded", r["status"]
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "P1", chk
assert "still dirty after repair" in chk["detail"], chk
heals = [h for h in r.get("heals", []) if h["check"] == "repo_hygiene"]
assert heals and heals[0]["status"] == "failed", heals
' "$out3"; then
  ok "3: dirty main still dirty after repair escalates to P1 and exits 1"
else
  bad "3: P1 escalation after failed repair (rc=$rc3): $(cat "$tmp/err3") $out3"
fi

# 4. Second --auto-heal run with the same state ledger: skips repeat repair (one-attempt cap) and still escalates to P1.
set +e
out4=$(HELD_REPO="$repo" FLEET_PULL_LSOF="$tmp/bin/lsof_held" run_health "$tmp/out4" "$tmp/state3.json" --auto-heal 2>"$tmp/err4")
rc4=$?
set -e
if [ "$rc4" = 1 ] && python3 -c '
import json, sys
r = json.loads(sys.argv[1])
chk = {c["name"]: c for c in r["hosts"][0]["checks"]}["repo_hygiene"]
assert chk["level"] == "P1", chk
assert "repair skipped" in chk["detail"], chk
heals = [h for h in r.get("heals", []) if h["check"] == "repo_hygiene"]
assert heals and heals[0]["status"] == "escalate", heals
' "$out4"; then
  ok "4: second --auto-heal respects one-attempt cap and escalates to P1 with accurate detail"
else
  bad "4: repeat escalation (rc=$rc4): $(cat "$tmp/err4") $out4"
fi

echo "fleet-health-dirty-main: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
