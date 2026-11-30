#!/usr/bin/env bash
# Runs the sketchybar battery plugin with stub pmset and sketchybar first on PATH.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
PLUGIN="$ROOT/.config/sketchybar/plugins/battery.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/bin"
cat > "$TEST_ROOT/bin/pmset" <<'STUB'
#!/bin/sh
cat "$PMSET_OUT"
STUB
cat > "$TEST_ROOT/bin/sketchybar" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SKETCHYBAR_LOG"
STUB
chmod +x "$TEST_ROOT/bin/pmset" "$TEST_ROOT/bin/sketchybar"
export PATH="$TEST_ROOT/bin:$PATH" PMSET_OUT="$TEST_ROOT/pmset.out" SKETCHYBAR_LOG="$TEST_ROOT/sketchybar.log" NAME=battery

run() { # run <pmset output>; sets status, stderr in $TEST_ROOT/err
  printf '%s\n' "$1" > "$PMSET_OUT"
  : > "$SKETCHYBAR_LOG"
  status=0
  sh "$PLUGIN" 2> "$TEST_ROOT/err" || status=$?
}

run "Now drawing from 'AC Power'"
[ "$status" -eq 0 ] || { echo "FAIL: no battery exit $status"; exit 1; }
[ ! -s "$TEST_ROOT/err" ] || { echo 'FAIL: no battery wrote to stderr:'; cat "$TEST_ROOT/err"; exit 1; }
[ ! -s "$SKETCHYBAR_LOG" ] || { echo 'FAIL: no battery called sketchybar:'; cat "$SKETCHYBAR_LOG"; exit 1; }
echo 'PASS: no percentage exits 0, quiet, no sketchybar call'

run "Now drawing from 'Battery Power'
 -InternalBattery-0 (id=1)	75%; discharging; 4:00 remaining present: true"
[ "$status" -eq 0 ] && [ ! -s "$TEST_ROOT/err" ] || { echo 'FAIL: battery run errored'; exit 1; }
[ "$(cat "$SKETCHYBAR_LOG")" = '--set battery icon=􀺸 label=75%' ] || { echo "FAIL: battery args: $(cat "$SKETCHYBAR_LOG")"; exit 1; }
echo 'PASS: battery power args'

run "Now drawing from 'AC Power'
 -InternalBattery-0 (id=1)	75%; charging; 1:00 remaining present: true"
[ "$status" -eq 0 ] && [ ! -s "$TEST_ROOT/err" ] || { echo 'FAIL: AC run errored'; exit 1; }
[ "$(cat "$SKETCHYBAR_LOG")" = '--set battery icon=􀢋 label=75%' ] || { echo "FAIL: AC args: $(cat "$SKETCHYBAR_LOG")"; exit 1; }
echo 'PASS: AC power args'
