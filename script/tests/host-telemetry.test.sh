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
HOST_TELEMETRY_OS=Darwin \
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

# Linux mode: Postgres (pg_isready, connection slots, data dir disk free) and systemd units (#3083)
mkdir -p "$tmp/pgdata" "$tmp/linux-bin"
cat >"$tmp/linux-bin/pg_isready" <<EOF
#!/usr/bin/env bash
if [ -f "$tmp/pg.down" ]; then
  echo "password=${secret} host=private.db.internal" >&2
  exit 2
fi
echo "accepting connections"
exit 0
EOF
cat >"$tmp/linux-bin/psql" <<EOF
#!/usr/bin/env bash
if [ -f "$tmp/pg.high" ]; then
  echo "93,100"
else
  echo "18,100"
fi
echo "secret=${secret}" >&2
exit 0
EOF
cat >"$tmp/linux-bin/systemctl" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "--user is-active dotfiles-host-telemetry.timer") echo "active"; exit 0 ;;
  "is-active postgresql.service")
    if [ -f "$tmp/sd.down" ]; then echo "failed"; exit 3; fi
    echo "active"; exit 0 ;;
  *) echo "inactive"; exit 3 ;;
esac
EOF
chmod +x "$tmp/linux-bin/pg_isready" "$tmp/linux-bin/psql" "$tmp/linux-bin/systemctl"

linux_ok="$tmp/state/linux-ok.json"
HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/nope-agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/nope-claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_ISREADY="$tmp/linux-bin/pg_isready" \
  HOST_TELEMETRY_PSQL="$tmp/linux-bin/psql" \
  HOST_TELEMETRY_PG_DATA_DIR="$tmp/pgdata" \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/linux-bin/systemctl" \
  HOST_TELEMETRY_SYSTEMD_UNITS="dotfiles-host-telemetry.timer,system:postgresql.service" \
  bash "$script" --out "$linux_ok"

python3 - "$linux_ok" "$secret" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
assert sys.argv[2] not in raw
assert "private.db.internal" not in raw
d = json.loads(raw)
pg = d["postgres"]
assert pg["installed"] is True and pg["ready"] is True and pg["status"] == "ready", pg
assert pg["connections_used"] == 18 and pg["max_connections"] == 100 and pg["connection_slot_pct"] == 18.0, pg
assert isinstance(pg["data_disk_free_gb"], (int, float)) and pg["data_disk_status"] == "ok", pg
units = d["systemd"]["units"]
assert units["dotfiles-host-telemetry.timer"] == {"active": True, "state": "active"}, units
assert units["system:postgresql.service"] == {"active": True, "state": "active"}, units
PY
check "linux telemetry collects healthy postgres and systemd without leaks" true

# Darwin mode omits linux-only postgres and systemd sections
python3 - "$out_file" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert "postgres" not in d and "systemd" not in d, d.keys()
PY
check "darwin telemetry omits linux-only postgres and systemd sections" true

# Negative paths: failed pg_isready, >90% connections, inactive systemd unit, credential URL in PG_HOST
: >"$tmp/pg.down"
: >"$tmp/sd.down"
linux_bad="$tmp/state/linux-bad.json"
HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/nope-agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/nope-claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_ISREADY="$tmp/linux-bin/pg_isready" \
  HOST_TELEMETRY_PSQL="$tmp/linux-bin/psql" \
  HOST_TELEMETRY_PG_DATA_DIR="$tmp/no-such-pgdata" \
  HOST_TELEMETRY_SYSTEMCTL="$tmp/linux-bin/systemctl" \
  HOST_TELEMETRY_SYSTEMD_UNITS="dotfiles-host-telemetry.timer,system:postgresql.service" \
  bash "$script" --out "$linux_bad"
python3 - "$linux_bad" "$secret" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
assert sys.argv[2] not in raw
d = json.loads(raw)
pg = d["postgres"]
assert pg["ready"] is False and pg["status"] == "not_ready", pg
assert pg["data_disk_free_gb"] is None and pg["data_disk_status"] == "missing", pg
assert d["systemd"]["units"]["system:postgresql.service"] == {"active": False, "state": "failed"}, d["systemd"]
PY
rm -f "$tmp/pg.down" "$tmp/sd.down"

: >"$tmp/pg.high"
linux_high="$tmp/state/linux-high.json"
HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/nope-agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/nope-claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_ISREADY="$tmp/linux-bin/pg_isready" \
  HOST_TELEMETRY_PSQL="$tmp/linux-bin/psql" \
  HOST_TELEMETRY_PG_DATA_DIR="$tmp/pgdata" \
  bash "$script" --out "$linux_high"
python3 - "$linux_high" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["postgres"]["connection_slot_pct"] == 93.0, d["postgres"]
PY
rm -f "$tmp/pg.high"

linux_url="$tmp/state/linux-url.json"
HOST_TELEMETRY_OS=Linux \
  HOST_TELEMETRY_AGY="$tmp/nope-agy" \
  HOST_TELEMETRY_CLAUDE="$tmp/nope-claude" \
  HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_PG_HOST="postgres://user:${secret}@private.host:5432/db" \
  HOST_TELEMETRY_PG_ISREADY="$tmp/linux-bin/pg_isready" \
  bash "$script" --out "$linux_url"
python3 - "$linux_url" "$secret" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
assert sys.argv[2] not in raw and "private.host" not in raw
d = json.loads(raw)
assert d["postgres"]["ready"] is False and d["postgres"]["status"] == "error", d["postgres"]
PY
check "linux telemetry negative paths and URL rejection emit no secrets" true

echo "PASS: host-telemetry ($pass passed, $fail failed)"
[ "$fail" -eq 0 ]
