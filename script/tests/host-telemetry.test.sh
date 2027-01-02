#!/usr/bin/env bash
# Unit tests for script/host-telemetry.sh and usage-gate.py host-telemetry / agy usage TSV parsing.
# Uses synthetic non-personal emails and planted secrets to verify zero leakage.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh disable=SC1091
. "$root/script/tests/lib/asdf-pin.sh"
script="$root/script/host-telemetry.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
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
    echo "FAIL $desc" >&2
  fi
}

shellcheck -x --severity=error "$script"

secret="PLANTEDSECRET9876543210"
fake_email="worker@example.test"
mkdir -p "$tmp/bin" "$tmp/state"

cat >"$tmp/bin/agy" <<EOF
#!/usr/bin/env bash
if [ -n "\${SSH_CONNECTION:-}\${SSH_TTY:-}\${SSH_CLIENT:-}" ]; then
  echo "ssh vars leaked" >&2
  exit 1
fi
case "\$*" in
  "login --status")
    echo "Signed in as ${fake_email} (Google OAuth)."
    ;;
  "usage")
    printf '\x1b[32m\rFetching...\rGemini Models\tWeekly Limit Remaining\t98%%\t2027-01-03T02:53:50Z\n'
    printf 'Gemini Models\tFive Hour Limit Remaining\t97%%\t2026-12-27T09:53:50Z\n'
    printf 'Claude and GPT models\tWeekly Limit Remaining\t90%%\t2027-01-03T04:52:27Z\n'
    printf 'Claude and GPT models\tFive Hour Limit Remaining\t4%%\t2026-12-27T09:52:27Z\n'
    ;;
  *)
    exit 2
    ;;
esac
EOF

cat >"$tmp/bin/claude" <<EOF
#!/usr/bin/env bash
cat <<JSON
{
  "loggedIn": true,
  "authMethod": "claude.ai",
  "loginExpiresAt": "2027-01-22T08:26:47.111Z",
  "email": "${fake_email}",
  "orgName": "Private Org",
  "accessToken": "sk-ant-${secret}"
}
JSON
EOF

cat >"$tmp/bin/orca" <<EOF
#!/usr/bin/env bash
echo "1.4.323"
EOF

chmod +x "$tmp/bin/agy" "$tmp/bin/claude" "$tmp/bin/orca"

out_file="$tmp/state/host-telemetry.json"
SSH_CONNECTION="1 2 3 4" SSH_TTY="/dev/ttys0" SSH_CLIENT="1 2 3" \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  bash "$script" --out "$out_file"

check "host-telemetry writes output JSON" test -f "$out_file"
check "host-telemetry leaves no temp files" bash -c '[ "$(find "$1" -type f | wc -l | tr -d " ")" = 1 ]' _ "$tmp/state"
check "host-telemetry never leaks email or secret" bash -c '! grep -Eq "$1|$2|Private Org|accessToken" "$3"' _ "$secret" "$fake_email" "$out_file"
mode=$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$out_file")
check "host-telemetry writes mode 0600" test "$mode" = "0o600"

python3 - "$out_file" "$fake_email" <<'PY'
import hashlib, json, sys
data = json.load(open(sys.argv[1]))
assert data["schema"] == 1
assert isinstance(data["generated_at_epoch"], int)
assert data["agy"]["signed_in"] is True
expected_hash = hashlib.sha256(sys.argv[2].lower().encode()).hexdigest()[:12]
assert data["agy"]["account_id_hash"] == expected_hash
assert data["agy"]["usage_ok"] is True
assert data["agy"]["pools"]["gemini"]["weekly_remaining_pct"] == 98
assert data["agy"]["pools"]["gemini"]["five_hour_remaining_pct"] == 97
assert data["agy"]["pools"]["claude"]["five_hour_remaining_pct"] == 4
assert data["agy"]["pools"]["claude"]["five_hour_resets_at"] == "2026-12-27T09:52:27Z"
assert data["claude"] == {
    "installed": True,
    "logged_in": True,
    "auth_method": "claude.ai",
    "expires_at": "2027-01-22T08:26:47.111Z",
}
assert data["orca"]["alive"] is True
assert data["orca"]["version"] == "1.4.323"
PY
check "host-telemetry JSON schema and parsed values match" true

# Verify scheduler template printers
plist="$tmp/agent.plist"
DOTFILES_DIR="$root" bash "$script" --print-launchagent >"$plist"
python3 - "$plist" <<'PY'
import plistlib, sys
data = plistlib.load(open(sys.argv[1], "rb"))
assert data["Label"] == "com.dotfiles.host-telemetry"
assert data["StartInterval"] == 300
assert data["RunAtLoad"] is True
assert data["ProgramArguments"][-1].endswith("/script/host-telemetry.sh")
PY
check "print-launchagent emits valid plist with StartInterval=300" true

svc=$(DOTFILES_DIR="$root" bash "$script" --print-systemd-service)
tmr=$(DOTFILES_DIR="$root" bash "$script" --print-systemd-timer)
check "print-systemd-service runs host-telemetry.sh" bash -c 'grep -q "script/host-telemetry.sh" <<<"$1"' _ "$svc"
check "print-systemd-timer fires every 5min" bash -c 'grep -q "OnUnitActiveSec=5min" <<<"$1"' _ "$tmr"

# Missing/failing CLIs do not crash host-telemetry.sh
missing_out="$tmp/state-missing/host-telemetry.json"
HOST_TELEMETRY_AGY="$tmp/nope-agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/nope-claude" \
  HOST_TELEMETRY_ORCA="$tmp/nope-orca" \
  bash "$script" --out "$missing_out"
python3 - "$missing_out" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["agy"]["installed"] is False and data["agy"]["signed_in"] is False
assert data["claude"]["installed"] is False and data["claude"]["logged_in"] is False
assert data["orca"]["alive"] is False
PY
check "missing CLIs produce safe JSON without crashing" true

# Usage-gate error on unknown flag
bad_rc=0
bash "$script" --unknown-flag >/dev/null 2>&1 || bad_rc=$?
check "unknown flag exits 2" test "$bad_rc" -eq 2

# Usage-gate.py telemetry consumption and 5-hour vs weekly window math
python3 - "$root" "$tmp" <<'PY'
import importlib.util, json, os, sys, time
from datetime import datetime, timezone, timedelta
from unittest import mock

root, tmp = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("ug", os.path.join(root, "script/usage-gate.py"))
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)

def iso(ts):
    return datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

NOW = 1_800_000_000.0
FIVE_H = NOW + 2 * 3600
WEEK = NOW + 6 * 86400

# 1. parse_agy_usage_tsv
tsv = (
    f"\x1b[2K\rLoading...\rGemini Models\tWeekly Limit Remaining\t98%\t{iso(WEEK)}\n"
    f"Gemini Models\tFive Hour Limit Remaining\t4%\t{iso(FIVE_H)}\n"
    f"Claude and GPT models\tWeekly Limit Remaining\t3%\t{iso(WEEK)}\n"
    f"Claude and GPT models\tFive Hour Limit Remaining\t80%\t{iso(FIVE_H)}\n"
)
parsed = ug.parse_agy_usage_tsv(tsv)
assert parsed["gemini"]["weekly_remaining_pct"] == 98.0
assert parsed["gemini"]["five_hour_remaining_pct"] == 4.0
assert parsed["claude"]["weekly_remaining_pct"] == 3.0
assert parsed["claude"]["five_hour_remaining_pct"] == 80.0

# 2. 5-hour cap uses five-hour reset timestamp, NOT weekly reset timestamp
tele_path = os.path.join(tmp, "tele.json")
with open(tele_path, "w") as f:
    json.dump({
        "schema": 1,
        "generated_at": iso(NOW - 60),
        "generated_at_epoch": int(NOW - 60),
        "agy": {
            "signed_in": True,
            "pools": {
                "gemini": {
                    "weekly_remaining_pct": 90,
                    "weekly_resets_at": iso(WEEK),
                    "five_hour_remaining_pct": 4,
                    "five_hour_resets_at": iso(FIVE_H),
                },
                "claude": {
                    "weekly_remaining_pct": 3,
                    "weekly_resets_at": iso(WEEK),
                    "five_hour_remaining_pct": 80,
                    "five_hour_resets_at": iso(FIVE_H),
                },
            },
        },
    }, f)

with mock.patch.object(ug, "HOST_TELEMETRY_FILE", tele_path), \
        mock.patch.object(ug, "BANNER_FILE", os.path.join(tmp, "no-banner.json")), \
        mock.patch.object(ug, "antigravity_pools", side_effect=AssertionError("GetUserStatus must not be called")), \
        mock.patch.object(ug.time, "time", return_value=NOW):
    pools = ug.antigravity_reading()
    pro = ug.antigravity_result(pools, 95, NOW, pool="gemini-pro")
    assert pro["verdict"] == "blocked", pro
    assert pro["weekly_used"] == 96.0, pro
    assert pro["blocking_window"] == "five_hour", pro
    assert pro["resets_at_iso"] == iso(FIVE_H), pro
    assert pro["blocked_until_iso"] == iso(FIVE_H), pro
    assert pro["blocked_until"] == FIVE_H, pro
    assert "blind" not in pro, pro
    assert "host-telemetry" in pro["source"], pro

    # Weekly cap uses weekly reset timestamp
    claude_pool = ug.antigravity_result(pools, 95, NOW, pool="claude")
    assert claude_pool["verdict"] == "blocked", claude_pool
    assert claude_pool["weekly_used"] == 97.0, claude_pool
    assert claude_pool["blocking_window"] == "weekly", claude_pool
    assert claude_pool["resets_at_iso"] == iso(WEEK), claude_pool

# 3. Both 5-hour and weekly windows exceed ceiling -> report LATER blocking reset timestamp (weekly)
both_path = os.path.join(tmp, "both.json")
with open(both_path, "w") as f:
    json.dump({
        "schema": 1,
        "generated_at_epoch": int(NOW - 30),
        "agy": {
            "signed_in": True,
            "pools": {
                "gemini": {
                    "weekly_remaining_pct": 4,
                    "weekly_resets_at": iso(WEEK),
                    "five_hour_remaining_pct": 2,
                    "five_hour_resets_at": iso(FIVE_H),
                }
            },
        },
    }, f)
both_pools = ug.antigravity_telemetry_pools(both_path, now=NOW)
both_res = ug.antigravity_result(both_pools, 95, NOW, pool="gemini-pro")
assert both_res["verdict"] == "blocked", both_res
assert both_res["weekly_used"] == 98.0, both_res
assert both_res["blocking_window"] == "weekly", both_res
assert both_res["resets_at_iso"] == iso(WEEK), both_res
assert both_res["blocked_until_iso"] == iso(WEEK), both_res
assert both_res["blocked_until"] == WEEK, both_res

# 4. Tie in used % picks later reset timestamp
tie_path = os.path.join(tmp, "tie.json")
with open(tie_path, "w") as f:
    json.dump({
        "schema": 1,
        "generated_at_epoch": int(NOW - 30),
        "agy": {
            "signed_in": True,
            "pools": {
                "gemini": {
                    "weekly_remaining_pct": 4,
                    "weekly_resets_at": iso(WEEK),
                    "five_hour_remaining_pct": 4,
                    "five_hour_resets_at": iso(FIVE_H),
                }
            },
        },
    }, f)
tie_pools = ug.antigravity_telemetry_pools(tie_path, now=NOW)
assert tie_pools["gemini-pro"]["resets_at_iso"] == iso(WEEK)
assert tie_pools["gemini-pro"]["window"] == "weekly"

# 4. Expired 5-hour window is skipped in favor of future weekly window
exp_path = os.path.join(tmp, "exp.json")
with open(exp_path, "w") as f:
    json.dump({
        "schema": 1,
        "generated_at_epoch": int(NOW - 30),
        "agy": {
            "signed_in": True,
            "pools": {
                "gemini": {
                    "weekly_remaining_pct": 85,
                    "weekly_resets_at": iso(WEEK),
                    "five_hour_remaining_pct": 0,
                    "five_hour_resets_at": iso(NOW - 10),
                }
            },
        },
    }, f)
exp_pools = ug.antigravity_telemetry_pools(exp_path, now=NOW)
assert exp_pools["gemini-pro"]["pct"] == 15.0
assert exp_pools["gemini-pro"]["window"] == "weekly"

# 5. Negative paths: missing, corrupt, wrong schema, stale (>15m) all return None without crashing
assert ug.antigravity_telemetry_pools(os.path.join(tmp, "missing.json"), now=NOW) is None

corrupt_path = os.path.join(tmp, "corrupt.json")
with open(corrupt_path, "w") as f:
    f.write("{not json")
assert ug.antigravity_telemetry_pools(corrupt_path, now=NOW) is None

bad_schema_path = os.path.join(tmp, "badschema.json")
with open(bad_schema_path, "w") as f:
    json.dump({"schema": 99, "generated_at_epoch": int(NOW), "agy": {"signed_in": True, "pools": {}}}, f)
assert ug.antigravity_telemetry_pools(bad_schema_path, now=NOW) is None

stale_path = os.path.join(tmp, "stale.json")
with open(stale_path, "w") as f:
    json.dump({
        "schema": 1,
        "generated_at_epoch": int(NOW - 16 * 60),
        "agy": {
            "signed_in": True,
            "pools": {"gemini": {"weekly_remaining_pct": 90, "weekly_resets_at": iso(WEEK)}},
        },
    }, f)
assert ug.antigravity_telemetry_pools(stale_path, now=NOW) is None

# Stale telemetry falls back cleanly to legacy GetUserStatus
with mock.patch.object(ug, "HOST_TELEMETRY_FILE", stale_path), \
        mock.patch.object(ug, "BANNER_FILE", os.path.join(tmp, "no-banner.json")), \
        mock.patch.object(ug, "antigravity_pools", return_value=None), \
        mock.patch.object(ug.time, "time", return_value=NOW):
    assert ug.antigravity_reading() is None
    res = ug.antigravity_result({}, 95, NOW, pool="gemini-pro")
    assert res["verdict"] == "allowed" and res.get("blind") is True
PY
check "usage-gate.py TSV parsing, window math, and negative paths" true

# Linux mode: Postgres (pg_isready, connection slots, data disk) and systemd user/system unit health.
pg_data="$tmp/pgdata"
mkdir -p "$pg_data" "$tmp/xdg/systemd/user"
: >"$tmp/xdg/systemd/user/dotfiles-host-telemetry.timer"

pg_secret="PGPASS_PLANTEDSECRET_999"
cat >"$tmp/bin/pg_isready" <<EOF
#!/usr/bin/env bash
echo "debug: password=${pg_secret}" >&2
[ ! -f "$tmp/pg.down" ] || exit 2
exit 0
EOF

cat >"$tmp/bin/psql" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/psql.args"
echo "debug: postgres://user:${pg_secret}@db.local/secretdb" >&2
if [ -f "$tmp/psql.fail" ]; then exit 1; fi
if [ -f "$tmp/pg.high" ]; then
  echo "95,100"
else
  echo "18,100"
fi
EOF

cat >"$tmp/bin/sudo" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/sudo.args"
if [ "\${1:-}" = "-n" ] && [ "\${2:-}" = "-u" ] && [ "\${3:-}" = "postgres" ]; then
  shift 3
  echo "42,100"
  exit 0
fi
exit 1
EOF

cat >"$tmp/bin/systemctl" <<EOF
#!/usr/bin/env bash
scope=system
if [ "\${1:-}" = "--user" ]; then scope=user; shift; fi
cmd=\${1:-}; shift || true
if [ "\$cmd" = "show" ]; then
  unit=\${*: -1}
  if [ "\$unit" = "dotfiles-host-telemetry.timer" ]; then
    if [ -f "$tmp/timer.down" ]; then
      printf 'LoadState=loaded\nType=\nActiveState=inactive\nResult=exit-code\n'
    else
      printf 'LoadState=loaded\nType=\nActiveState=active\nResult=success\n'
    fi
  elif [ "\$unit" = "dotfiles-wrap-up.service" ]; then
    printf 'LoadState=loaded\nType=oneshot\nActiveState=inactive\nResult=success\n'
  elif [ "\$unit" = "postgresql.service" ]; then
    if [ -f "$tmp/pgsvc.absent" ]; then
      printf 'LoadState=not-found\nActiveState=inactive\nUnitFileState=\n'
    elif [ -f "$tmp/pgsvc.down" ]; then
      printf 'LoadState=loaded\nType=notify\nActiveState=failed\nResult=exit-code\nUnitFileState=enabled\n'
    else
      printf 'LoadState=loaded\nType=notify\nActiveState=active\nResult=success\nUnitFileState=enabled\n'
    fi
  else
    printf 'LoadState=not-found\nType=\nActiveState=inactive\nResult=success\n'
  fi
  exit 0
fi
exit 1
EOF
chmod +x "$tmp/bin/pg_isready" "$tmp/bin/psql" "$tmp/bin/sudo" "$tmp/bin/systemctl"

linux_ok="$tmp/state-linux-ok/host-telemetry.json"
XDG_CONFIG_HOME="$tmp/xdg" \
  HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_ISREADY="$tmp/bin/pg_isready" \
  HOST_TELEMETRY_PSQL="$tmp/bin/psql" \
  HOST_TELEMETRY_PG_DATA_DIR="$pg_data" \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/bin/systemctl" \
  HOST_TELEMETRY_SYSTEMD_UNITS="dotfiles-host-telemetry.timer dotfiles-wrap-up.service" \
  HOST_TELEMETRY_SYSTEMD_SYSTEM_UNITS="postgresql.service" \
  bash "$script" --out "$linux_ok"
check "linux telemetry never leaks postgres credentials or db names" bash -c '! grep -Eq "$1|secretdb|db\.local|password=" "$2"' _ "$pg_secret" "$linux_ok"
check "psql called with -U postgres -d postgres" bash -c 'grep -q -- "-U postgres -d postgres" "$1"' _ "$tmp/psql.args"
python3 - "$linux_ok" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["schema"] == 1
pg = data["postgres"]
assert pg["enabled"] is True and pg["ready"] is True and pg["pg_isready_rc"] == 0, pg
assert pg["numbackends"] == 18 and pg["max_connections"] == 100 and pg["conn_used_pct"] == 18.0 and pg["conn_ok"] is True, pg
assert pg["disk_ok"] is True and isinstance(pg["disk_free_kb"], int) and isinstance(pg["disk_free_gb"], (int, float)), pg
sd = data["systemd"]
assert sd["available"] is True and sd["ok"] is True and len(sd["units"]) == 3, sd
assert all(u["ok"] is True for u in sd["units"]), sd
PY
check "linux healthy postgres and systemd telemetry match" true

# Negative path: >90% Postgres connection slots and failed systemd units
: >"$tmp/pg.high"
: >"$tmp/timer.down"
: >"$tmp/pgsvc.down"
linux_high="$tmp/state-linux-high/host-telemetry.json"
HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_ISREADY="$tmp/bin/pg_isready" \
  HOST_TELEMETRY_PSQL="$tmp/bin/psql" \
  HOST_TELEMETRY_PG_DATA_DIR="$pg_data" \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/bin/systemctl" \
  HOST_TELEMETRY_SYSTEMD_UNITS="dotfiles-host-telemetry.timer" \
  HOST_TELEMETRY_SYSTEMD_SYSTEM_UNITS="postgresql.service" \
  bash "$script" --out "$linux_high"
python3 - "$linux_high" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
pg = data["postgres"]
assert pg["ready"] is True and pg["conn_used_pct"] == 95.0 and pg["numbackends"] == 95, pg
sd = data["systemd"]
assert sd["ok"] is False, sd
assert [u["unit"] for u in sd["units"] if not u["ok"]] == ["dotfiles-host-telemetry.timer", "postgresql.service"], sd
PY
check "linux >90% connection slots and unhealthy systemd units recorded" true
rm -f "$tmp/pg.high" "$tmp/timer.down" "$tmp/pgsvc.down"

# Negative path: failed pg_isready skips psql and still captures disk free
: >"$tmp/pg.down"
linux_down="$tmp/state-linux-down/host-telemetry.json"
HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_ISREADY="$tmp/bin/pg_isready" \
  HOST_TELEMETRY_PSQL="$tmp/bin/psql" \
  HOST_TELEMETRY_PG_DATA_DIR="$pg_data" \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/bin/systemctl" \
  bash "$script" --out "$linux_down"
python3 - "$linux_down" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
pg = data["postgres"]
assert pg["enabled"] is True and pg["ready"] is False and pg["pg_isready_rc"] == 2, pg
assert pg["conn_ok"] is False and pg["conn_used_pct"] is None and pg["disk_ok"] is True, pg
PY
check "linux failed pg_isready records ready=false without leaking creds" true
rm -f "$tmp/pg.down"

# Darwin mode does not attach postgres/systemd blocks
darwin_out="$tmp/state-darwin/host-telemetry.json"
HOST_TELEMETRY_OS=Darwin \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  bash "$script" --out "$darwin_out"
python3 - "$darwin_out" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert "postgres" not in data and "systemd" not in data, sorted(data)
PY
check "darwin mode omits linux postgres and systemd blocks" true

# Linux peer-auth fallback: when direct psql fails, retry via sudo -n -u postgres psql -d postgres.
: >"$tmp/psql.fail"
: >"$tmp/sudo.args"
linux_sudo="$tmp/state-linux-sudo/host-telemetry.json"
HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_ISREADY="$tmp/bin/pg_isready" \
  HOST_TELEMETRY_PSQL="$tmp/bin/psql" \
  HOST_TELEMETRY_SUDO="$tmp/bin/sudo" \
  HOST_TELEMETRY_PG_DATA_DIR="$pg_data" \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/bin/systemctl" \
  bash "$script" --out "$linux_sudo"
check "psql peer-auth fallback invokes sudo -n -u postgres" bash -c 'grep -q -- "-n -u postgres .*psql -d postgres" "$1"' _ "$tmp/sudo.args"
python3 - "$linux_sudo" <<'PY'
import json, sys
pg = json.load(open(sys.argv[1]))["postgres"]
assert pg["conn_ok"] is True and pg["numbackends"] == 42 and pg["conn_used_pct"] == 42.0, pg
PY
check "linux sudo fallback parses connection utilization" true
rm -f "$tmp/psql.fail"

# Linux client-only host: pg_isready on PATH without active/enabled postgresql.service stays disabled.
fake_pg_home="$tmp/fake-pg-home"
mkdir -p "$fake_pg_home/.local/bin"
ln -sf "$tmp/bin/pg_isready" "$fake_pg_home/.local/bin/pg_isready"
ln -sf "$tmp/bin/psql" "$fake_pg_home/.local/bin/psql"
: >"$tmp/pgsvc.absent"
linux_client="$tmp/state-linux-client/host-telemetry.json"
env -u HOST_TELEMETRY_PG_ENABLED -u HOST_TELEMETRY_PG_ISREADY -u HOST_TELEMETRY_PSQL \
  -u HOST_TELEMETRY_PG_HOST -u HOST_TELEMETRY_PG_PORT -u HOST_TELEMETRY_PG_DATA_DIR \
  HOME="$fake_pg_home" \
  HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/bin/systemctl" \
  bash "$script" --out "$linux_client"
python3 - "$linux_client" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["postgres"] == {"enabled": False}, data["postgres"]
PY
check "linux client-only host with pg_isready keeps postgres disabled" true

# Linux server auto-detect: pg_isready on PATH with active postgresql.service enables postgres checks.
rm -f "$tmp/pgsvc.absent"
linux_autoserver="$tmp/state-linux-autoserver/host-telemetry.json"
env -u HOST_TELEMETRY_PG_ENABLED -u HOST_TELEMETRY_PG_ISREADY -u HOST_TELEMETRY_PSQL \
  -u HOST_TELEMETRY_PG_HOST -u HOST_TELEMETRY_PG_PORT -u HOST_TELEMETRY_PG_DATA_DIR \
  HOME="$fake_pg_home" \
  HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/bin/systemctl" \
  bash "$script" --out "$linux_autoserver"
python3 - "$linux_autoserver" <<'PY'
import json, sys
pg = json.load(open(sys.argv[1]))["postgres"]
assert pg["enabled"] is True and pg["ready"] is True and pg["conn_used_pct"] == 18.0, pg
PY
check "linux server host with active postgresql.service auto-enables postgres checks" true

# Linux mode with HOST_TELEMETRY_PG_ENABLED=0 marks postgres enabled=false and empty systemd units
linux_nopg="$tmp/state-linux-nopg/host-telemetry.json"
XDG_CONFIG_HOME="$tmp/empty-xdg" \
  HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_ENABLED=0 \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/nonexistent-systemctl" \
  bash "$script" --out "$linux_nopg"
python3 - "$linux_nopg" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["postgres"] == {"enabled": False}, data["postgres"]
assert data["systemd"]["units"] == [] and data["systemd"]["ok"] is True, data["systemd"]
PY
check "linux non-DB host with no configured units marks postgres disabled and systemd empty" true

# Orca Antigravity account identity: subject present + null subject lowercase email fallback + no secret leak.
cat >"$tmp/bin/orca-agy-sub" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "account" ] && [ "\${2:-}" = "list" ]; then
  cat <<JSON
{
  "ok": true,
  "result": {
    "antigravity": {
      "activeAccountId": "acct-1",
      "accounts": [
        {"id": "acct-1", "email": "Acct.One@Example.Test", "subject": "sub-alpha-001", "accessToken": "ya29.${secret}"},
        {"id": "acct-2", "email": "Acct.Two@Example.Test", "subject": null}
      ],
      "currentAccount": {"email": "Acct.One@Example.Test", "subject": null}
    }
  }
}
JSON
  exit 0
fi
echo "1.4.323"
EOF

cat >"$tmp/bin/orca-agy-nullsub" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "account" ] && [ "\${2:-}" = "list" ]; then
  cat <<JSON
{
  "ok": true,
  "result": {
    "antigravity": {
      "activeAccountId": "acct-2",
      "accounts": [
        {"id": "acct-2", "email": "Worker.Two@Example.Test", "subject": null}
      ],
      "currentAccount": {"email": "Worker.Two@Example.Test", "subject": null}
    }
  }
}
JSON
  exit 0
fi
echo "1.4.323"
EOF
chmod +x "$tmp/bin/orca-agy-sub" "$tmp/bin/orca-agy-nullsub"

agy_sub_out="$tmp/state-agy-sub/host-telemetry.json"
HOST_TELEMETRY_OS=Darwin \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca-agy-sub" \
  bash "$script" --out "$agy_sub_out"
check "agy identity telemetry never leaks tokens" bash -c '! grep -Eq "$1|accessToken|ya29\." "$2"' _ "$secret" "$agy_sub_out"
python3 - "$agy_sub_out" <<'PY'
import json, sys
agy = json.load(open(sys.argv[1]))["agy"]
assert agy["account_subject"] == "sub-alpha-001", agy
assert agy["account_email"] == "acct.one@example.test", agy
assert agy["account_key"] == "sub-alpha-001", agy
assert agy["saved_account_keys"] == ["sub-alpha-001", "acct.two@example.test"], agy
PY
check "host-telemetry records Antigravity account_subject, normalized account_email, and saved_account_keys" true

agy_null_out="$tmp/state-agy-null/host-telemetry.json"
HOST_TELEMETRY_OS=Darwin \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca-agy-nullsub" \
  bash "$script" --out "$agy_null_out"
python3 - "$agy_null_out" <<'PY'
import json, sys
agy = json.load(open(sys.argv[1]))["agy"]
assert agy["account_subject"] is None, agy
assert agy["account_email"] == "worker.two@example.test", agy
assert agy["account_key"] == "worker.two@example.test", agy
assert agy["saved_account_keys"] == ["worker.two@example.test"], agy
PY
check "host-telemetry tolerates null subject with lowercase normalized email fallback" true

# Negative paths: orca account list failure, timeout, bad JSON, and token-like values.
cat >"$tmp/bin/orca-agy-fail" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "account" ] && [ "${2:-}" = "list" ]; then
  echo "orca daemon unavailable" >&2
  exit 1
fi
echo "1.4.323"
EOF

cat >"$tmp/bin/orca-agy-timeout" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "account" ] && [ "${2:-}" = "list" ]; then
  sleep 3
  exit 0
fi
echo "1.4.323"
EOF

cat >"$tmp/bin/orca-agy-badjson" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "account" ] && [ "${2:-}" = "list" ]; then
  echo "{not valid json"
  exit 0
fi
echo "1.4.323"
EOF

cat >"$tmp/bin/orca-agy-tokens" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "account" ] && [ "\${2:-}" = "list" ]; then
  cat <<JSON
{
  "ok": true,
  "result": {
    "antigravity": {
      "activeAccountId": "acct-tok",
      "accounts": [
        {"id": "acct-tok", "email": "ghp_${secret}@example.test", "subject": "ya29.${secret}"},
        {"id": "acct-clean", "email": "Clean.User@Example.Test", "subject": "eyJhbGciOiJSUzI1NiJ9.${secret}"}
      ],
      "currentAccount": {"email": "sk-${secret}@example.test", "subject": "1//${secret}"}
    }
  }
}
JSON
  exit 0
fi
echo "1.4.323"
EOF
chmod +x "$tmp/bin/orca-agy-fail" "$tmp/bin/orca-agy-timeout" "$tmp/bin/orca-agy-badjson" "$tmp/bin/orca-agy-tokens"

for neg_case in fail timeout badjson; do
  neg_out="$tmp/state-agy-${neg_case}/host-telemetry.json"
  HOST_TELEMETRY_OS=Darwin \
    HOST_TELEMETRY_TIMEOUT=1 \
    HOST_TELEMETRY_AGY="$tmp/bin/agy" \
    HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
    HOST_TELEMETRY_ORCA="$tmp/bin/orca-agy-${neg_case}" \
    bash "$script" --out "$neg_out"
  python3 - "$neg_out" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
agy = data["agy"]
assert agy["signed_in"] is True and agy["usage_ok"] is True, agy
assert agy["account_email"] is None, agy
assert agy["account_subject"] is None, agy
assert agy["account_key"] is None, agy
assert "saved_account_keys" not in agy, agy
PY
  check "host-telemetry writes null identity and omits saved_account_keys when orca account list ${neg_case}s" true
done

agy_tok_out="$tmp/state-agy-tokens/host-telemetry.json"
HOST_TELEMETRY_OS=Darwin \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca-agy-tokens" \
  bash "$script" --out "$agy_tok_out"
check "host-telemetry drops token-like subject and email values" bash -c '! grep -Eq "$1|ya29\.|ghp_|eyJ|sk-|1//" "$2"' _ "$secret" "$agy_tok_out"
python3 - "$agy_tok_out" <<'PY'
import json, sys
agy = json.load(open(sys.argv[1]))["agy"]
assert agy["account_subject"] is None, agy
assert agy["account_email"] is None, agy
assert agy["account_key"] is None, agy
assert agy["saved_account_keys"] == ["clean.user@example.test"], agy
PY
check "host-telemetry keeps only non-token saved_account_keys" true

# Issue #3561: never mix two Antigravity accounts, keep normal emails holding sk-/eyj, handle "Not logged in" exit 0.
cat >"$tmp/bin/orca-agy-json" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "account" ] && [ "${2:-}" = "list" ]; then
  printf '%s\n' "${TEST_ORCA_ACCOUNT_JSON}"
  exit 0
fi
echo "1.4.323"
EOF
chmod +x "$tmp/bin/orca-agy-json"

run_agy_identity_case() {
  local out_path=$1 payload=$2
  TEST_ORCA_ACCOUNT_JSON="$payload" \
    HOST_TELEMETRY_OS=Darwin \
    HOST_TELEMETRY_AGY="$tmp/bin/agy" \
    HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
    HOST_TELEMETRY_ORCA="$tmp/bin/orca-agy-json" \
    bash "$script" --out "$out_path"
}

run_agy_identity_case "$tmp/state-agy-mix-email/host-telemetry.json" \
  '{"ok":true,"result":{"antigravity":{"activeAccountId":"acct-1","accounts":[{"id":"acct-1","email":"first@example.com","subject":null},{"id":"acct-2","email":"second@example.com","subject":"sub-second-002"}],"currentAccount":{"email":"second@example.com","subject":"sub-second-002"}}}}'
run_agy_identity_case "$tmp/state-agy-mix-sub/host-telemetry.json" \
  '{"ok":true,"result":{"antigravity":{"activeAccountId":"acct-1","accounts":[{"id":"acct-1","email":null,"subject":"sub-first-001"},{"id":"acct-2","email":"second@example.com","subject":"sub-second-002"}],"currentAccount":{"email":"second@example.com","subject":"sub-second-002"}}}}'
run_agy_identity_case "$tmp/state-agy-same-email/host-telemetry.json" \
  '{"ok":true,"result":{"antigravity":{"activeAccountId":"acct-1","accounts":[{"id":"acct-1","email":"First@Example.com","subject":null}],"currentAccount":{"email":"first@example.com","subject":"sub-first-001"}}}}'
run_agy_identity_case "$tmp/state-agy-no-selected/host-telemetry.json" \
  '{"ok":true,"result":{"antigravity":{"accounts":[],"currentAccount":{"email":"fallback@example.test","subject":"sub-fallback-001"}}}}'
run_agy_identity_case "$tmp/state-agy-desk/host-telemetry.json" \
  '{"ok":true,"result":{"antigravity":{"activeAccountId":"acct-desk","accounts":[{"id":"acct-desk","email":"desk-team@example.test","subject":null},{"id":"acct-hey","email":"heyjude@example.test","subject":null},{"id":"acct-jwt","email":"eyJtoken@example.test","subject":null}],"currentAccount":{"email":"desk-team@example.test","subject":null}}}}'
run_agy_identity_case "$tmp/state-agy-heyjude/host-telemetry.json" \
  '{"ok":true,"result":{"antigravity":{"activeAccountId":"acct-hey","accounts":[{"id":"acct-desk","email":"desk-team@example.test","subject":null},{"id":"acct-hey","email":"heyjude@example.test","subject":null}],"currentAccount":{"email":"heyjude@example.test","subject":null}}}}'

python3 - "$tmp" <<'PY'
import json, os, sys
tmp = sys.argv[1]
def load_agy(name):
    return json.load(open(os.path.join(tmp, name, "host-telemetry.json")))["agy"]

mix_email = load_agy("state-agy-mix-email")
assert mix_email["account_email"] == "first@example.com", mix_email
assert mix_email["account_subject"] is None, mix_email
assert mix_email["account_key"] == "first@example.com", mix_email

mix_sub = load_agy("state-agy-mix-sub")
assert mix_sub["account_subject"] == "sub-first-001", mix_sub
assert mix_sub["account_email"] is None, mix_sub
assert mix_sub["account_key"] == "sub-first-001", mix_sub

same_email = load_agy("state-agy-same-email")
assert same_email["account_email"] == "first@example.com", same_email
assert same_email["account_subject"] == "sub-first-001", same_email
assert same_email["account_key"] == "sub-first-001", same_email

no_sel = load_agy("state-agy-no-selected")
assert no_sel["account_email"] == "fallback@example.test", no_sel
assert no_sel["account_subject"] == "sub-fallback-001", no_sel
assert no_sel["account_key"] == "sub-fallback-001", no_sel

desk = load_agy("state-agy-desk")
assert desk["account_email"] == "desk-team@example.test", desk
assert desk["account_key"] == "desk-team@example.test", desk
assert desk["saved_account_keys"] == ["desk-team@example.test", "heyjude@example.test"], desk

hey = load_agy("state-agy-heyjude")
assert hey["account_email"] == "heyjude@example.test", hey
assert hey["account_key"] == "heyjude@example.test", hey
PY
check "host-telemetry never mixes two accounts and keeps normal emails holding sk- or eyj" true

cat >"$tmp/bin/agy-not-logged-in" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "login --status")
    echo "Not logged in"
    exit 0
    ;;
  "usage")
    touch "$tmp/not-logged-in-usage-called"
    exit 1
    ;;
  *)
    exit 2
    ;;
esac
EOF
chmod +x "$tmp/bin/agy-not-logged-in"

not_logged_out="$tmp/state-agy-not-logged-in/host-telemetry.json"
HOST_TELEMETRY_OS=Darwin \
  HOST_TELEMETRY_AGY="$tmp/bin/agy-not-logged-in" \
  HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  bash "$script" --out "$not_logged_out"
python3 - "$not_logged_out" <<'PY'
import json, sys
agy = json.load(open(sys.argv[1]))["agy"]
assert agy["signed_in"] is False, agy
assert agy["account_id_hash"] is None, agy
assert agy["usage_ok"] is False and agy["pools"] == {}, agy
PY
check "host-telemetry treats 'Not logged in' with exit 0 as signed_in=false" test ! -e "$tmp/not-logged-in-usage-called"

# Memory alert thresholds match check_memory in fleet-health-check.sh and malformed readings do not crash.
cat >"$tmp/bin/sysctl-mem" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -n) echo "25769803776" ;;
  vm.swapusage) echo "vm.swapusage: total = 32768.00M  used = ${TEST_SWAP:-0.00M}  free = 32768.00M  (encrypted)" ;;
esac
EOF
cat >"$tmp/bin/vm_stat-mem" <<'EOF'
#!/usr/bin/env bash
echo "Mach Virtual Memory Statistics: (page size of 16384 bytes)"
echo "Pages free: ${TEST_FREE_PAGES:-500000}."
echo "Pages inactive: 0."
echo "Pages speculative: 0."
EOF
cat >"$tmp/bin/memory_pressure-mem" <<'EOF'
#!/usr/bin/env bash
echo "System-wide memory free percentage: ${TEST_MEMPCT:-85}%"
EOF
cat >"$tmp/bin/ps-mem" <<'EOF'
#!/usr/bin/env bash
echo "    1     0 /sbin/launchd"
EOF
cat >"$tmp/bin/xcrun-mem" <<'EOF'
#!/usr/bin/env bash
echo '{"devices":{}}'
EOF
chmod +x "$tmp/bin/sysctl-mem" "$tmp/bin/vm_stat-mem" "$tmp/bin/memory_pressure-mem" "$tmp/bin/ps-mem" "$tmp/bin/xcrun-mem"

run_mem_telemetry() {
  local out_path=$1 mempct=$2 swap=$3 pages=$4
  HOST_TELEMETRY_OS=Darwin HOST_TELEMETRY_HOSTNAME=mac-test \
    HOST_TELEMETRY_AGY="$tmp/bin/agy" HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
    HOST_TELEMETRY_SYSCTL="$tmp/bin/sysctl-mem" HOST_TELEMETRY_VM_STAT="$tmp/bin/vm_stat-mem" \
    HOST_TELEMETRY_MEMORY_PRESSURE="$tmp/bin/memory_pressure-mem" HOST_TELEMETRY_PS="$tmp/bin/ps-mem" \
    HOST_TELEMETRY_XCRUN="$tmp/bin/xcrun-mem" HOST_TELEMETRY_HEAVY_GATE_DIR="$tmp/hg-none" \
    TEST_MEMPCT="$mempct" TEST_SWAP="$swap" TEST_FREE_PAGES="$pages" \
    bash "$script" --out "$out_path"
}

run_mem_telemetry "$tmp/mem-busy.json" 42 3.00G 445645
run_mem_telemetry "$tmp/mem-lazy.json" 85 8.50G 1382810
run_mem_telemetry "$tmp/mem-low22.json" 22 1.00G 500000
run_mem_telemetry "$tmp/mem-combo-swap.json" 32 6.00G 500000
run_mem_telemetry "$tmp/mem-combo-free.json" 32 2.00G 200000
run_mem_telemetry "$tmp/mem-combo-ok.json" 32 5.50G 500000
run_mem_telemetry "$tmp/mem-swap12.json" 85 12.00G 1382810
run_mem_telemetry "$tmp/mem-swap8-active.json" 46 8.00G 500000
run_mem_telemetry "$tmp/mem-malformed.json" 1.2.3 1.2.3G 500000

python3 - "$tmp" <<'PY'
import json, os, sys
tmp = sys.argv[1]
def load(name):
    return json.load(open(os.path.join(tmp, name)))["memory"]

busy = load("mem-busy.json")
assert busy["status"] == "ok" and busy["alerts"] == [], busy

lazy = load("mem-lazy.json")
assert lazy["status"] == "ok" and lazy["alerts"] == [], lazy

combo_ok = load("mem-combo-ok.json")
assert combo_ok["status"] == "ok" and combo_ok["alerts"] == [], combo_ok

low22 = load("mem-low22.json")
assert low22["status"] == "fail" and any(a.startswith("low_mempct:") for a in low22["alerts"]), low22
assert not any(a.startswith("high_swap:") for a in low22["alerts"]), low22

combo_swap = load("mem-combo-swap.json")
assert combo_swap["status"] == "fail" and any(a.startswith("low_mempct:") for a in combo_swap["alerts"]), combo_swap
assert not any(a.startswith("high_swap:") for a in combo_swap["alerts"]), combo_swap

combo_free = load("mem-combo-free.json")
assert combo_free["status"] == "fail" and any(a.startswith("low_mempct:") for a in combo_free["alerts"]), combo_free

swap12 = load("mem-swap12.json")
assert swap12["status"] == "fail" and any(a.startswith("high_swap:") for a in swap12["alerts"]), swap12
assert not any(a.startswith("low_mempct:") for a in swap12["alerts"]), swap12

swap8 = load("mem-swap8-active.json")
assert swap8["status"] == "fail" and any(a.startswith("high_swap:") for a in swap8["alerts"]), swap8
assert not any(a.startswith("low_mempct:") for a in swap8["alerts"]), swap8

malformed = load("mem-malformed.json")
assert malformed["mempct"] is None and malformed["swapused_gb"] is None, malformed
assert malformed["status"] == "ok" and malformed["alerts"] == [], malformed
PY
check "host-telemetry memory alerts match check_memory limits and tolerate malformed readings" true

echo "PASS: host-telemetry ($pass passed, $fail failed)"
[ "$fail" -eq 0 ]
