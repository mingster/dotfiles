#!/usr/bin/env bash
# #2584: worker and stock simulator cleanup in weekly-cache-clean.sh, with a fake xcrun that serves fixture simctl JSON.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
fails=0
check() { local name=$1; shift; if "$@"; then echo "ok: $name"; else echo "FAIL: $name"; fails=$((fails+1)); sed 's/^/  | /' "$tmp/out"; fi; }
has() { grep -qF -- "$1" "$tmp/out"; }
# Any simctl delete or erase of a simulator UDID (the fixtures use U-* UDIDs; "delete unavailable" does not match).
mutated() { grep -q 'simctl \(delete\|erase\) U-' "$FAKE_XCRUN_LOG"; }

mkdir -p "$tmp/bin"
cat > "$tmp/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_XCRUN_LOG"
case "$*" in
  '--find simctl') exit 0 ;;
  'simctl list devicetypes -j') cat "$FAKE_TYPES_FILE" ;;
  'simctl list devices -j') cat "$FAKE_DEVICES_FILE" ;;
  'simctl delete unavailable'|'simctl delete '*|'simctl erase '*) exit 0 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/xcrun"

export HOME=$tmp/home
devices=$HOME/Library/Developer/CoreSimulator/Devices
mkdir -p "$devices"
export PATH="$tmp/bin:$PATH"
export FAKE_XCRUN_LOG=$tmp/xcrun.log FAKE_TYPES_FILE=$tmp/types.json FAKE_DEVICES_FILE=$tmp/devices.json
# Sourcing stops before the main flow; clean_simulators, now and dry come from the script and the case below.
set --
. "$root/script/weekly-cache-clean.sh"

# ts <days>: ISO 8601 boot time that many days before the script's clock, as simctl writes it.
ts() { jq -rn --argjson n "$now" --argjson d "$1" '($n - $d * 86400) | todate'; }

types() {
  cat > "$FAKE_TYPES_FILE" <<'JSON'
{"devicetypes":[{"name":"iPhone 17e"},{"name":"iPad Pro 13-inch (M5)"},{"name":"Apple Watch Series 11 (46mm)"}]}
JSON
}

# Fixture: worker names of every kind, stock names, booted and fresh devices, a fractional-second timestamp,
# and two devices with no lastBootedAt that fall back to their folder mtime.
fixture() {
  touch -t 202001010000 "$devices/U-VER-M"
  mkdir -p "$devices/U-IMPL-N"
  cat > "$FAKE_DEVICES_FILE" <<JSON
{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
 {"udid":"U-IMPL-A","name":"impl-a-sim","state":"Shutdown","lastBootedAt":"$(ts 5 | sed 's/Z$/.123Z/')"},
 {"udid":"U-VER-B","name":"verify-b-ipad","state":"Shutdown","lastBootedAt":"$(ts 4)"},
 {"udid":"U-RED-C","name":"redesign-c-sim","state":"Shutdown","lastBootedAt":"$(ts 10)"},
 {"udid":"U-QA-D","name":"qa1-live","state":"Shutdown","lastBootedAt":"$(ts 4)"},
 {"udid":"U-IMPL-E","name":"impl-e-sim","state":"Shutdown","lastBootedAt":"$(ts 1)"},
 {"udid":"U-IMPL-F","name":"impl-f-sim","state":"Booted","lastBootedAt":"$(ts 30)"},
 {"udid":"U-STOCK-G","name":"iPhone 17e","state":"Shutdown","lastBootedAt":"$(ts 20)"},
 {"udid":"U-STOCK-H","name":"iPad Pro 13-inch (M5)","state":"Shutdown","lastBootedAt":"$(ts 13)"},
 {"udid":"U-STOCK-I","name":"iPhone 17e","state":"Booted","lastBootedAt":"$(ts 30)"},
 {"udid":"U-VER-M","name":"verify-m-sim","state":"Shutdown"},
 {"udid":"U-IMPL-N","name":"impl-n-sim","state":"Shutdown"},
 {"udid":"U-QA-S","name":"qa2-live","state":"Shutdown","lastBootedAt":"$(ts 2)"}
]}}
JSON
}

# run <dry 1|0>: clean_simulators in its own shell. Output in $tmp/out, status in $rc, simctl calls in $FAKE_XCRUN_LOG.
run() {
  : > "$FAKE_XCRUN_LOG"
  ( dry=$1; failed=0; clean_simulators; exit "$failed" ) > "$tmp/out" 2>&1
  rc=$?
}

types; fixture

# Dry run: lists only the eligible candidates and changes nothing.
run 1
DESC="dry run exits 0 and never calls simctl delete or erase"
check_dry() { [ "$rc" -eq 0 ] && ! mutated; }
check "$DESC" check_dry
DESC="dry run lists the eligible worker deletes with their reasons"
check "$DESC" bash -c "grep -c '^would delete simulator' '$tmp/out' | grep -qx 5 && grep -q 'would delete simulator impl-a-sim (U-IMPL-A): worker, not booted for 5 days' '$tmp/out'"
DESC="dry run lists the eligible 14+ day stock erase"
check "$DESC" bash -c "grep -qx 'would erase simulator iPhone 17e (U-STOCK-G): stock, not booted for 20 days' '$tmp/out'"
DESC="dry run lists nothing for booted, fresh or 13-day stock devices"
check "$DESC" bash -c "! grep -qE 'U-(IMPL-E|IMPL-F|IMPL-N|QA-S|STOCK-H|STOCK-I)' '$tmp/out'"
DESC="dry run keeps the worker name list and the devicetypes names out of the output"
check "$DESC" bash -c "! grep -q 'impl-f-sim\|Apple Watch' '$tmp/out'"

# Apply: the same set is deleted or erased, one line per UDID.
types; fixture
run 0
DESC="apply exits 0"
check "$DESC" test "$rc" -eq 0
DESC="apply deletes the eligible worker simulators and erases the eligible stock one, nothing else"
expected=$tmp/expected
printf '%s\n' 'delete U-IMPL-A' 'delete U-QA-D' 'delete U-RED-C' 'delete U-VER-B' 'delete U-VER-M' 'erase U-STOCK-G' > "$expected"
actual=$tmp/actual
grep 'simctl \(delete\|erase\) U-' "$FAKE_XCRUN_LOG" | sed 's/^simctl //' | sort > "$actual"
check "$DESC" cmp -s "$expected" "$actual"
DESC="apply logs one line per deleted or erased UDID"
check "$DESC" bash -c "grep -c '^\(delete\|erase\) simulator' '$tmp/out' | grep -qx 6"
DESC="apply keeps the 1-day, 2-day and mtime-fresh workers"
check "$DESC" bash -c "! grep -q 'U-IMPL-E\|U-QA-S\|U-IMPL-N' '$FAKE_XCRUN_LOG'"

# Malformed simctl JSON: nothing is deleted or erased, and the run fails.
types
printf '{"devices": [oops' > "$FAKE_DEVICES_FILE"
run 0
DESC="unparseable device list exits non zero and touches no simulator"
check "$DESC" bash -c "[ '$rc' -ne 0 ] && ! grep -q 'simctl \(delete\|erase\) U-' '$FAKE_XCRUN_LOG' && grep -q 'cannot list simulators' '$tmp/out'"
fixture
printf '{"devicetypes": [oops' > "$FAKE_TYPES_FILE"
run 0
DESC="unparseable device types exits non zero and touches no simulator"
check "$DESC" bash -c "[ '$rc' -ne 0 ] && ! grep -q 'simctl \(delete\|erase\) U-' '$FAKE_XCRUN_LOG' && grep -q 'cannot read simulator device types' '$tmp/out'"
types
printf '{"devicetypes": []}' > "$FAKE_TYPES_FILE"
run 0
DESC="an empty device type list is treated as unreadable, so no simulator is touched"
check "$DESC" bash -c "[ '$rc' -ne 0 ] && ! grep -q 'simctl \(delete\|erase\) U-' '$FAKE_XCRUN_LOG'"

echo
if [ "$fails" -eq 0 ]; then echo "weekly-cache-clean-sims: all checks passed"; exit 0; fi
echo "weekly-cache-clean-sims: $fails failed"; exit 1
