#!/usr/bin/env bash
# Unit tests for script/prune-xcode-daily.sh and its wrap-up.sh --daily wiring (#3302).
# Runs hermetically in a temp HOME with fake ps, xcrun, du, and sort; never touches real Xcode or simulators.
set -euo pipefail

# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
here=$(cd "$(dirname "$0")/.." && pwd)
script="$here/prune-xcode-daily.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT

pass=0
fail=0
check() {
  local label=$1
  shift
  if "$@"; then
    pass=$((pass + 1))
    echo "ok   $label"
  else
    fail=$((fail + 1))
    echo "FAIL $label"
    if [ -f "$tmp/out" ]; then
      sed 's/^/  | /' "$tmp/out"
    fi
  fi
}

has() { grep -qF -- "$1" "$tmp/out"; }
not_has() { ! grep -qF -- "$1" "$tmp/out"; }

# Portable mtime setter (hours ago) across macOS and Linux.
set_age_hours() { # <hours> <path...>
  local hours=$1
  shift
  perl -e 'my $t = time() - ($ARGV[0] * 3600); shift; utime($t, $t, @ARGV) or die $!;' "$hours" "$@"
}

set_age_mins() { # <mins> <path...>
  local mins=$1
  shift
  perl -e 'my $t = time() - ($ARGV[0] * 60); shift; utime($t, $t, @ARGV) or die $!;' "$mins" "$@"
}

mkdir -p "$tmp/bin"

cat > "$tmp/bin/ps" <<'EOF'
#!/usr/bin/env bash
[ "${FAKE_PS_RC:-0}" = 0 ] || exit "$FAKE_PS_RC"
[ ! -f "${FAKE_PS_FILE:-}" ] || cat "$FAKE_PS_FILE"
EOF

cat > "$tmp/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_XCRUN_LOG"
case "$*" in
  '--find simctl') exit "${FAKE_FIND_SIMCTL_RC:-0}" ;;
  'simctl delete unavailable') exit "${FAKE_DELETE_UNAVAIL_RC:-0}" ;;
  'simctl list devices -j')
    [ "${FAKE_DEVICES_RC:-0}" = 0 ] || exit "$FAKE_DEVICES_RC"
    cat "$FAKE_DEVICES_FILE"
    ;;
  'simctl erase '*) exit "${FAKE_ERASE_RC:-0}" ;;
  'simctl runtime list -j')
    [ "${FAKE_RUNTIMES_RC:-0}" = 0 ] || exit "$FAKE_RUNTIMES_RC"
    cat "$FAKE_RUNTIMES_FILE"
    ;;
  'simctl runtime delete '*) exit "${FAKE_RT_DELETE_RC:-0}" ;;
  *) exit 1 ;;
esac
EOF

# Fake du: reads "<path>\t<kb>[\t<rc>]" lines from FAKE_DU_MAP, defaults to 100 KB (exit 0) if unlisted.
cat > "$tmp/bin/du" <<'EOF'
#!/usr/bin/env bash
target="${@: -1}"
if [ -n "${FAKE_DU_MAP:-}" ] && [ -f "$FAKE_DU_MAP" ]; then
  match=$(awk -F'\t' -v t="$target" '
    $1 == t { print $2 "\t" (NF >= 3 && $3 != "" ? $3 : 0); found = 1; exit }
    END { if (!found) exit 1 }
  ' "$FAKE_DU_MAP" || true)
  if [ -n "$match" ]; then
    val=${match%%$'\t'*}
    rc=${match#*$'\t'}
    [ -z "$val" ] || printf '%s\t%s\n' "$val" "$target"
    exit "$rc"
  fi
fi
printf '100\t%s\n' "$target"
EOF

# Fake sort rejecting -V to enforce macOS stock sort compatibility.
real_sort=$(command -v sort)
cat > "$tmp/bin/sort" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    *V*) echo "sort: illegal option -V" >&2; exit 2 ;;
  esac
done
exec "$real_sort" "\$@"
EOF

chmod +x "$tmp/bin/"*

export FAKE_PS_FILE="$tmp/ps.txt"
export FAKE_XCRUN_LOG="$tmp/xcrun.log"
export FAKE_DEVICES_FILE="$tmp/devices.json"
export FAKE_RUNTIMES_FILE="$tmp/runtimes.json"
export FAKE_DU_MAP="$tmp/du.map"

reset_fixture() {
  rm -rf "${tmp:?}/home" "${tmp:?}/external"
  mkdir -p "$tmp/home/Library/Developer/Xcode/DerivedData" \
    "$tmp/home/Library/Developer/CoreSimulator/Devices" \
    "$tmp/external/dd-target" \
    "$tmp/external/sim-target"
  : > "$FAKE_PS_FILE"
  : > "$FAKE_XCRUN_LOG"
  : > "$FAKE_DU_MAP"
  echo '{"devices":{}}' > "$FAKE_DEVICES_FILE"
  echo '{}' > "$FAKE_RUNTIMES_FILE"
  export HOME="$tmp/home"
  export XCODE_DERIVED_DATA_DIR="$tmp/home/Library/Developer/Xcode/DerivedData"
  export CORE_SIM_DEVICES_DIR="$tmp/home/Library/Developer/CoreSimulator/Devices"
  export XCODE_PRUNE_OS=Darwin
  export XCODE_PRUNE_PS="$tmp/bin/ps"
  export XCODE_PRUNE_XCRUN="$tmp/bin/xcrun"
  export XCODE_PRUNE_DU="$tmp/bin/du"
  unset XCODE_DERIVED_DATA_IDLE_HOURS XCODE_DERIVED_DATA_QUIET_HOURS XCODE_DERIVED_DATA_CAP_GB XCODE_DERIVED_DATA_CAP_KB
  unset SIM_DEVICE_CAP_GB SIM_DEVICE_CAP_KB
  unset FAKE_PS_RC FAKE_FIND_SIMCTL_RC FAKE_DELETE_UNAVAIL_RC FAKE_DEVICES_RC FAKE_ERASE_RC FAKE_RUNTIMES_RC FAKE_RT_DELETE_RC
}

run_prune() {
  rc=0
  PATH="$tmp/bin:$PATH" bash "$script" "$@" > "$tmp/out" 2>&1 || rc=$?
}

set_du_gb() { # <path> <gb>
  printf '%s\t%s\n' "$1" "$(( $2 * 1048576 ))" >> "$FAKE_DU_MAP"
}

set_du_raw() { # <path> <kb_or_text> <rc>
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$FAKE_DU_MAP"
}

seed_standard_fixture() {
  reset_fixture
  local dd="$XCODE_DERIVED_DATA_DIR"
  local sims="$CORE_SIM_DEVICES_DIR"
  local today
  today=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

  # DerivedData: stale (>24h), old-quiet (10h, 6GB), newer-quiet (5h, 6GB), active (30m, 3GB), and symlink.
  mkdir -p "$dd/Stale-old/Build" "$dd/Quiet-older/Build" "$dd/Quiet-newer/Build" "$dd/Active-fresh/Build" "$dd/Mixed-fresh/Build"
  echo x > "$dd/Stale-old/Build/a"
  echo x > "$dd/Quiet-older/Build/a"
  echo x > "$dd/Quiet-newer/Build/a"
  echo x > "$dd/Active-fresh/Build/a"
  echo x > "$dd/Mixed-fresh/Build/fresh"
  echo x > "$tmp/external/dd-target/keep"
  ln -s "$tmp/external/dd-target" "$dd/Linked-dd"

  set_age_hours 30 "$dd/Stale-old/Build/a" "$dd/Stale-old/Build" "$dd/Stale-old"
  set_age_hours 10 "$dd/Quiet-older/Build/a" "$dd/Quiet-older/Build" "$dd/Quiet-older"
  set_age_hours 5 "$dd/Quiet-newer/Build/a" "$dd/Quiet-newer/Build" "$dd/Quiet-newer"
  set_age_mins 30 "$dd/Active-fresh/Build/a" "$dd/Active-fresh/Build" "$dd/Active-fresh"
  set_age_hours 40 "$dd/Mixed-fresh" "$dd/Mixed-fresh/Build"
  set_age_mins 20 "$dd/Mixed-fresh/Build/fresh"

  set_du_gb "$dd/Stale-old" 4
  set_du_gb "$dd/Quiet-older" 6
  set_du_gb "$dd/Quiet-newer" 6
  set_du_gb "$dd/Active-fresh" 3
  set_du_gb "$dd/Mixed-fresh" 1

  # Simulators: bloated Shutdown booted today, small Shutdown, bloated Booted, symlinked Shutdown.
  mkdir -p "$sims/SIM-BLOATED" "$sims/SIM-SMALL" "$sims/SIM-BOOTED"
  echo x > "$sims/SIM-BLOATED/data"
  echo x > "$sims/SIM-SMALL/data"
  echo x > "$sims/SIM-BOOTED/data"
  echo x > "$tmp/external/sim-target/keep"
  ln -s "$tmp/external/sim-target" "$sims/SIM-LINK"

  set_du_gb "$sims/SIM-BLOATED" 18
  set_du_gb "$sims/SIM-SMALL" 2
  set_du_gb "$sims/SIM-BOOTED" 22
  set_du_gb "$sims/SIM-LINK" 15

  cat > "$FAKE_DEVICES_FILE" <<EOF
{
  "devices": {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-3": [
      {"udid": "SIM-BLOATED", "name": "iPhone 17", "state": "Shutdown", "lastBootedAt": "$today"},
      {"udid": "SIM-SMALL", "name": "iPhone 17e", "state": "Shutdown", "lastBootedAt": "$today"},
      {"udid": "SIM-BOOTED", "name": "iPhone 17 Pro", "state": "Booted", "lastBootedAt": "$today"},
      {"udid": "SIM-LINK", "name": "Linked Sim", "state": "Shutdown", "lastBootedAt": "$today"}
    ]
  }
}
EOF

  # Runtimes: iOS has 27.2 (superseded) and 27.3 (newest); watchOS has sole 11.2.
  cat > "$FAKE_RUNTIMES_FILE" <<'EOF'
{
  "RT-IOS-27-2": {
    "identifier": "RT-IOS-27-2",
    "platformIdentifier": "com.apple.platform.iphonesimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
    "state": "Ready",
    "version": "27.2",
    "deletable": true,
    "sizeBytes": 8388608000
  },
  "RT-IOS-27-3": {
    "identifier": "RT-IOS-27-3",
    "platformIdentifier": "com.apple.platform.iphonesimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-3",
    "state": "Ready",
    "version": "27.3",
    "deletable": true,
    "sizeBytes": 8931977716
  },
  "RT-WATCH-11-2": {
    "identifier": "RT-WATCH-11-2",
    "platformIdentifier": "com.apple.platform.watchsimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.watchOS-11-2",
    "state": "Ready",
    "version": "11.2",
    "deletable": true,
    "sizeBytes": 4194304000
  }
}
EOF
}

# 1. Non-Darwin no-op
seed_standard_fixture
XCODE_PRUNE_OS=Linux run_prune
check 'Linux exits 0' test "$rc" -eq 0
check 'Linux reports non-Darwin skip' has 'skipped, non-Darwin host'
check 'Linux leaves DerivedData untouched' test -d "$XCODE_DERIVED_DATA_DIR/Stale-old"
check 'Linux never calls xcrun' test ! -s "$FAKE_XCRUN_LOG"

# 2. Absent xcrun simctl no-op
seed_standard_fixture
FAKE_FIND_SIMCTL_RC=1 run_prune
check 'missing simctl exits 0' test "$rc" -eq 0
check 'missing simctl reports skip' has 'xcrun simctl is not available'
check 'missing simctl leaves DerivedData untouched' test -d "$XCODE_DERIVED_DATA_DIR/Stale-old"

# 3. Dry-run prints planned actions without mutating anything
seed_standard_fixture
run_prune --dry-run
check 'dry-run exits 0' test "$rc" -eq 0
check 'dry-run lists stale DerivedData' has "[dry-run] would remove stale DerivedData $XCODE_DERIVED_DATA_DIR/Stale-old"
check 'dry-run lists oversized oldest quiet DerivedData' has "[dry-run] would remove oversized DerivedData $XCODE_DERIVED_DATA_DIR/Quiet-older"
check 'dry-run does not list newer quiet DerivedData once under cap' not_has "$XCODE_DERIVED_DATA_DIR/Quiet-newer"
check 'dry-run does not list active DerivedData' not_has "$XCODE_DERIVED_DATA_DIR/Active-fresh"
check 'dry-run lists delete unavailable' has '[dry-run] would run: xcrun simctl delete unavailable'
check 'dry-run lists bloated Shutdown simulator' has '[dry-run] would erase simulator iPhone 17 (SIM-BLOATED)'
check 'dry-run lists superseded runtime' has '[dry-run] would delete superseded runtime com.apple.platform.iphonesimulator 27.2 (RT-IOS-27-2)'
check 'dry-run removes no DerivedData directories' test -d "$XCODE_DERIVED_DATA_DIR/Stale-old" -a -d "$XCODE_DERIVED_DATA_DIR/Quiet-older"
check 'dry-run makes no mutating simctl calls' bash -c '! grep -qE "^simctl (delete|erase|runtime delete)" "$1"' _ "$FAKE_XCRUN_LOG"

# 4. Active Xcode processes skip cleanly (negative path)
for proc in \
  '00:10 xcodebuild -scheme App build' \
  '00:15 /Applications/Xcode beta.app/Contents/Developer/usr/bin/simctl spawn booted log stream' \
  '01:02 /Applications/Xcode.app/Contents/Developer/Library/Xcode/Agents/xctest /tmp/AppTests.xctest' \
  '00:04 env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun simctl boot U1'; do
  seed_standard_fixture
  printf '  %s\n' "$proc" > "$FAKE_PS_FILE"
  run_prune
  check "active process skips cleanly ($proc)" test "$rc" -eq 0
  check "active process reports busy ($proc)" has 'Xcode process is running'
  check "active process keeps DerivedData ($proc)" test -d "$XCODE_DERIVED_DATA_DIR/Stale-old"
  check "active process makes no mutating simctl calls ($proc)" bash -c '! grep -qE "^simctl (delete|erase|runtime delete)" "$1"' _ "$FAKE_XCRUN_LOG"
done

seed_standard_fixture
FAKE_PS_RC=1 run_prune
check 'unreadable ps exits 0 and skips' test "$rc" -eq 0
check 'unreadable ps keeps DerivedData' test -d "$XCODE_DERIVED_DATA_DIR/Stale-old"

# Non-Xcode daemons / prompts do not block cleanup.
seed_standard_fixture
cat > "$FAKE_PS_FILE" <<'EOF'
  10:00 /Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/XPCServices/com.apple.CoreSimulator.CoreSimulatorService.xpc/Contents/MacOS/com.apple.CoreSimulator.CoreSimulatorService
  00:05 claude -p run xcodebuild later
EOF
run_prune
check 'apply with non-Xcode processes exits 0' test "$rc" -eq 0
check 'stale DerivedData (>24h) removed' test ! -e "$XCODE_DERIVED_DATA_DIR/Stale-old"
check 'old DerivedData dir with fresh file inside preserved' test -f "$XCODE_DERIVED_DATA_DIR/Mixed-fresh/Build/fresh"
check 'oversized oldest quiet DerivedData (10h, 6GB) removed to get under 10GB cap' test ! -e "$XCODE_DERIVED_DATA_DIR/Quiet-older"
check 'newer quiet DerivedData (5h, 6GB) kept once remaining total (10GB) is under cap' test -d "$XCODE_DERIVED_DATA_DIR/Quiet-newer"
check 'active DerivedData (<2h) preserved' test -d "$XCODE_DERIVED_DATA_DIR/Active-fresh"
check 'symlinked DerivedData skipped and target preserved' test -L "$XCODE_DERIVED_DATA_DIR/Linked-dd" -a -f "$tmp/external/dd-target/keep"
check 'simctl delete unavailable ran' grep -qxF 'simctl delete unavailable' "$FAKE_XCRUN_LOG"
check 'bloated Shutdown simulator booted today erased' grep -qxF 'simctl erase SIM-BLOATED' "$FAKE_XCRUN_LOG"
check 'small Shutdown simulator untouched' bash -c '! grep -qxF "simctl erase SIM-SMALL" "$1"' _ "$FAKE_XCRUN_LOG"
check 'bloated Booted simulator untouched' bash -c '! grep -qxF "simctl erase SIM-BOOTED" "$1"' _ "$FAKE_XCRUN_LOG"
check 'symlinked simulator skipped and target preserved' bash -c '! grep -qxF "simctl erase SIM-LINK" "$1" && [ -f "$2" ]' _ "$FAKE_XCRUN_LOG" "$tmp/external/sim-target/keep"
check 'superseded Ready runtime 27.2 deleted' grep -qxF 'simctl runtime delete RT-IOS-27-2' "$FAKE_XCRUN_LOG"
check 'newest Ready runtime 27.3 kept' bash -c '! grep -qxF "simctl runtime delete RT-IOS-27-3" "$1"' _ "$FAKE_XCRUN_LOG"
check 'sole Ready watchOS runtime kept' bash -c '! grep -qxF "simctl runtime delete RT-WATCH-11-2" "$1"' _ "$FAKE_XCRUN_LOG"

# 5. Active (<2h) DerivedData is never pruned even when total exceeds cap
reset_fixture
mkdir -p "$XCODE_DERIVED_DATA_DIR/VeryActive-1" "$XCODE_DERIVED_DATA_DIR/VeryActive-2"
set_age_mins 15 "$XCODE_DERIVED_DATA_DIR/VeryActive-1" "$XCODE_DERIVED_DATA_DIR/VeryActive-2"
set_du_gb "$XCODE_DERIVED_DATA_DIR/VeryActive-1" 8
set_du_gb "$XCODE_DERIVED_DATA_DIR/VeryActive-2" 8
run_prune
check 'over-cap active (<2h) DerivedData stays untouched' test "$rc" -eq 0 -a -d "$XCODE_DERIVED_DATA_DIR/VeryActive-1" -a -d "$XCODE_DERIVED_DATA_DIR/VeryActive-2"

# Symlinked DerivedData root is skipped
reset_fixture
rmdir "$XCODE_DERIVED_DATA_DIR"
mkdir -p "$tmp/external/real-dd/Old-proj"
set_age_hours 48 "$tmp/external/real-dd/Old-proj"
ln -s "$tmp/external/real-dd" "$XCODE_DERIVED_DATA_DIR"
run_prune
check 'symlinked DerivedData root skipped and target preserved' test "$rc" -eq 0 -a -d "$tmp/external/real-dd/Old-proj"

# 6. Runtime version sorting without sort -V (27.10 > 27.3 > 27.2), Booted protection, non-Ready, and deletable=false
reset_fixture
cat > "$FAKE_DEVICES_FILE" <<'EOF'
{
  "devices": {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-3": [
      {"udid": "BOOT-27-3", "name": "Booted on 27.3", "state": "Booted"}
    ]
  }
}
EOF
cat > "$FAKE_RUNTIMES_FILE" <<'EOF'
{
  "RT-27-2": {
    "identifier": "RT-27-2",
    "platformIdentifier": "com.apple.platform.iphonesimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
    "state": "Ready",
    "version": "27.2",
    "deletable": true,
    "sizeBytes": 7000000000
  },
  "RT-27-3": {
    "identifier": "RT-27-3",
    "platformIdentifier": "com.apple.platform.iphonesimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-3",
    "state": "Ready",
    "version": "27.3",
    "deletable": true,
    "sizeBytes": 8000000000
  },
  "RT-27-10": {
    "identifier": "RT-27-10",
    "platformIdentifier": "com.apple.platform.iphonesimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-10",
    "state": "Ready",
    "version": "27.10",
    "deletable": true,
    "sizeBytes": 9000000000
  },
  "RT-27-1-LOCKED": {
    "identifier": "RT-27-1-LOCKED",
    "platformIdentifier": "com.apple.platform.iphonesimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-1",
    "state": "Ready",
    "version": "27.1",
    "deletable": false,
    "sizeBytes": 6000000000
  },
  "RT-TV-18-1": {
    "identifier": "RT-TV-18-1",
    "platformIdentifier": "com.apple.platform.appletvsimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.tvOS-18-1",
    "state": "Ready",
    "version": "18.1",
    "deletable": true
  },
  "RT-TV-18-2-DL": {
    "identifier": "RT-TV-18-2-DL",
    "platformIdentifier": "com.apple.platform.appletvsimulator",
    "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.tvOS-18-2",
    "state": "Downloading",
    "version": "18.2",
    "deletable": true
  }
}
EOF
run_prune
check 'numeric version sort without sort -V exits 0' test "$rc" -eq 0
check '27.2 deleted when 27.10 is newest' grep -qxF 'simctl runtime delete RT-27-2' "$FAKE_XCRUN_LOG"
check '27.10 (highest numerically, not 27.3) kept' bash -c '! grep -qxF "simctl runtime delete RT-27-10" "$1"' _ "$FAKE_XCRUN_LOG"
check 'older 27.3 runtime used by Booted simulator kept' bash -c '! grep -qxF "simctl runtime delete RT-27-3" "$1"' _ "$FAKE_XCRUN_LOG"
check 'non-deletable runtime kept' bash -c '! grep -qxF "simctl runtime delete RT-27-1-LOCKED" "$1"' _ "$FAKE_XCRUN_LOG"
check 'sole Ready tvOS runtime kept when newer one is Downloading' bash -c '! grep -qxF "simctl runtime delete RT-TV-18-1" "$1"' _ "$FAKE_XCRUN_LOG"

# 7. Malformed runtime JSON and malformed device JSON fail safely (negative paths)
reset_fixture
echo '{not valid json' > "$FAKE_RUNTIMES_FILE"
run_prune
check 'malformed runtime JSON exits 1' test "$rc" -eq 1
check 'malformed runtime JSON deletes no runtimes' bash -c '! grep -q "^simctl runtime delete" "$1"' _ "$FAKE_XCRUN_LOG"

reset_fixture
echo '{bad devices' > "$FAKE_DEVICES_FILE"
cat > "$FAKE_RUNTIMES_FILE" <<'EOF'
{
  "RT-A": {"identifier": "RT-A", "platformIdentifier": "com.apple.platform.iphonesimulator", "state": "Ready", "version": "27.2"},
  "RT-B": {"identifier": "RT-B", "platformIdentifier": "com.apple.platform.iphonesimulator", "state": "Ready", "version": "27.3"}
}
EOF
run_prune
check 'malformed device JSON exits 1' test "$rc" -eq 1
check 'malformed device JSON erases no simulators and deletes no runtimes' bash -c '! grep -qE "^simctl (erase|runtime delete)" "$1"' _ "$FAKE_XCRUN_LOG"

# 8. Unreadable du size logs simulator/DerivedData skip, does not erase/remove it, and still prunes readable ones (#3587)
reset_fixture
mkdir -p "$XCODE_DERIVED_DATA_DIR/DD-UNREADABLE" "$XCODE_DERIVED_DATA_DIR/DD-STALE"
set_age_hours 30 "$XCODE_DERIVED_DATA_DIR/DD-UNREADABLE" "$XCODE_DERIVED_DATA_DIR/DD-STALE"
set_du_raw "$XCODE_DERIVED_DATA_DIR/DD-UNREADABLE" '' 1
set_du_gb "$XCODE_DERIVED_DATA_DIR/DD-STALE" 4

mkdir -p "$CORE_SIM_DEVICES_DIR/SIM-UNREADABLE" "$CORE_SIM_DEVICES_DIR/SIM-NONNUM" "$CORE_SIM_DEVICES_DIR/SIM-READABLE-BIG"
set_du_raw "$CORE_SIM_DEVICES_DIR/SIM-UNREADABLE" "$((18 * 1048576))" 1
set_du_raw "$CORE_SIM_DEVICES_DIR/SIM-NONNUM" 'err' 0
set_du_gb "$CORE_SIM_DEVICES_DIR/SIM-READABLE-BIG" 18

cat > "$FAKE_DEVICES_FILE" <<'EOF'
{
  "devices": {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-3": [
      {"udid": "SIM-UNREADABLE", "name": "iPhone 17 Unreadable", "state": "Shutdown"},
      {"udid": "SIM-NONNUM", "name": "iPhone 17 NonNum", "state": "Shutdown"},
      {"udid": "SIM-READABLE-BIG", "name": "iPhone 17 Readable", "state": "Shutdown"}
    ]
  }
}
EOF

run_prune --dry-run
check 'dry-run with unmeasurable simulator exits 0' test "$rc" -eq 0
check 'dry-run logs unmeasurable simulator' has 'skip simulator iPhone 17 Unreadable (SIM-UNREADABLE): could not measure size'
check 'dry-run logs non-numeric du simulator' has 'skip simulator iPhone 17 NonNum (SIM-NONNUM): could not measure size'
check 'dry-run still plans erase for readable oversized simulator' has '[dry-run] would erase simulator iPhone 17 Readable (SIM-READABLE-BIG)'
check 'dry-run logs unmeasurable DerivedData' has "skip DerivedData $XCODE_DERIVED_DATA_DIR/DD-UNREADABLE: could not measure size"

: > "$FAKE_XCRUN_LOG"
run_prune
check 'apply with unmeasurable simulator exits 0' test "$rc" -eq 0
check 'apply logs unmeasurable simulator' has 'skip simulator iPhone 17 Unreadable (SIM-UNREADABLE): could not measure size'
check 'apply logs non-numeric du simulator' has 'skip simulator iPhone 17 NonNum (SIM-NONNUM): could not measure size'
check 'unmeasurable simulator is not erased' bash -c '! grep -qxF "simctl erase SIM-UNREADABLE" "$1"' _ "$FAKE_XCRUN_LOG"
check 'non-numeric du simulator is not erased' bash -c '! grep -qxF "simctl erase SIM-NONNUM" "$1"' _ "$FAKE_XCRUN_LOG"
check 'readable oversized simulator is still erased' grep -qxF 'simctl erase SIM-READABLE-BIG' "$FAKE_XCRUN_LOG"
check 'unmeasurable DerivedData is logged and preserved' test -d "$XCODE_DERIVED_DATA_DIR/DD-UNREADABLE"
check 'unmeasurable DerivedData logs could not measure' has "skip DerivedData $XCODE_DERIVED_DATA_DIR/DD-UNREADABLE: could not measure size"
check 'readable stale DerivedData is still removed' test ! -e "$XCODE_DERIVED_DATA_DIR/DD-STALE"

# 9. wrap-up.sh --daily wiring (apply, --dry-run, and spent budget)
wu="$tmp/wrap-up-daily"
mkdir -p "$wu/bin" "$wu/home" "$wu/state" "$wu/logs" "$wu/agent-state" "$wu/scripts"
printf 'coordinator other-host\n' > "$wu/agent-state/coordinator.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$wu/noop.sh"
cat > "$wu/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') echo '{"ok":true,"result":{"repos":[]}}' ;;
  *) echo '{"ok":true,"result":{"workers":[],"worktrees":[],"terminals":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
for tool in brew bun; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$wu/bin/$tool"
done
ln -s "$here/lib" "$wu/scripts/lib"
ln -s "$here/wrap-up.sh" "$wu/scripts/wrap-up.sh"
cat > "$wu/scripts/prune-xcode-daily.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "${*:-<no-args>}" >> "$FAKE_WRAPUP_XCODE_LOG"
echo "prune-xcode-daily: mock ran ($*)"
FAKE
chmod +x "$wu/noop.sh" "$wu/bin/"* "$wu/scripts/prune-xcode-daily.sh"

run_wrap_up() {
  local extra_args=("$@")
  rc=0
  (
    export PATH="$wu/bin:$PATH"
    export HOME="$wu/home"
    export FAKE_WRAPUP_XCODE_LOG="$wu/xcode-calls.log"
    export WRAP_UP_ORCA_APP_BIN="$wu/bin"
    export WRAP_UP_EXTRA_BIN=''
    export WRAP_UP_WORKSPACES_ROOT="$wu/workspaces"
    export AGENT_STATE_DIR="$wu/agent-state"
    export BOARD_DONE_COORDINATOR_CONF="$wu/agent-state/coordinator.conf"
    export WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1'
    export WRAP_UP_SCHEDULED_CORES_CMD='echo 4'
    export WRAP_UP_SCHEDULED_WRAP_UP="$wu/noop.sh"
    export WRAP_UP_WEEKLY_CLEAN="$wu/noop.sh"
    export WRAP_UP_NEXT_PRUNE="$wu/noop.sh"
    export WRAP_UP_GIT_CLEAR="$wu/noop.sh"
    export WRAP_UP_LOW_DISK_GB=0
    export WRAP_UP_STATE_DIR="$wu/state"
    export WRAP_UP_DAILY_LOG="$wu/logs/daily.log"
    unset WRAP_UP_XCODE_PRUNE
    bash "$wu/scripts/wrap-up.sh" --daily ${extra_args[@]+"${extra_args[@]}"}
  ) > "$tmp/out" 2>&1 || rc=$?
}

: > "$wu/xcode-calls.log"
run_wrap_up
check 'wrap-up --daily exits 0 and invokes prune-xcode-daily.sh' test "$rc" -eq 0 -a -s "$wu/xcode-calls.log"
check 'wrap-up --daily runs prune-xcode-daily.sh without --dry-run' grep -qxF '<no-args>' "$wu/xcode-calls.log"
check 'wrap-up --daily logs xcode lines via daily_say' grep -qF 'xcode: prune-xcode-daily: mock ran ()' "$wu/logs/daily-detail.log"

: > "$wu/xcode-calls.log"
run_wrap_up --dry-run
check 'wrap-up --daily --dry-run passes --dry-run to prune-xcode-daily.sh' grep -qxF -- '--dry-run' "$wu/xcode-calls.log"
check 'wrap-up --daily --dry-run reports xcode line to output' has 'xcode: prune-xcode-daily: mock ran (--dry-run)'

: > "$wu/xcode-calls.log"
WRAP_UP_DAILY_HOST_BUDGET=0 run_wrap_up
check 'wrap-up --daily skips prune-xcode-daily.sh when host budget is spent' test ! -s "$wu/xcode-calls.log"
check 'wrap-up --daily logs xcode prune budget deferral' grep -qF 'Skip xcode prune: round budget spent' "$wu/logs/daily-detail.log"

[ "$fail" -eq 0 ] || { echo "$fail failed"; exit 1; }
echo "all $pass passed"
