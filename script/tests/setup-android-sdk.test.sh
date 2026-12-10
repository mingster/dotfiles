#!/usr/bin/env bash
# Tests for script/setup-android-sdk.sh (offline, all external tools stubbed).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
SCRIPT="$ROOT/script/setup-android-sdk.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

stubs="$T/stubs"
log="$T/log"
mkdir -p "$stubs"
: > "$log"
export LOG="$log"

# ── Stub: uname (macOS arm64 by default) ──────────────────────────────────────
cat > "$stubs/uname" <<'SH'
#!/usr/bin/env bash
case "$1" in -s) echo Darwin ;; -m) echo arm64 ;; *) echo Unknown ;; esac
SH
chmod +x "$stubs/uname"

# ── Stub: java (version 21) ───────────────────────────────────────────────────
cat > "$stubs/java" <<'SH'
#!/usr/bin/env bash
case "$*" in *version*) printf 'openjdk version "21.0.3"\n' >&2 ;; esac
SH
chmod +x "$stubs/java"

# ── Stub: sdkmanager (logs via $LOG, creates package dirs) ────────────────────
cat > "$stubs/sdkmanager" <<'SH'
#!/usr/bin/env bash
printf "sdkmanager %s\n" "$*" >> "$LOG"
sdk_root=""
for arg in "$@"; do
  case "$arg" in --sdk_root=*) sdk_root="${arg#--sdk_root=}" ;; esac
done
for pkg in "$@"; do
  case "$pkg" in
    --*)                 continue ;;
    "platform-tools")   mkdir -p "${sdk_root}/platform-tools" && touch "${sdk_root}/platform-tools/adb" && chmod +x "${sdk_root}/platform-tools/adb" ;;
    platforms\;*)       mkdir -p "${sdk_root}/platforms/${pkg#platforms;}" ;;
    build-tools\;*)     mkdir -p "${sdk_root}/build-tools/${pkg#build-tools;}" ;;
    emulator)           mkdir -p "${sdk_root}/emulator" && touch "${sdk_root}/emulator/emulator" && chmod +x "${sdk_root}/emulator/emulator" ;;
    system-images\;*)
      rest="${pkg#system-images;}"
      api="${rest%%;*}"; rest2="${rest#*;}"; tag="${rest2%%;*}"; abi="${rest2##*;}"
      mkdir -p "${sdk_root}/system-images/${api}/${tag}/${abi}" ;;
    --licenses)         while read -r _; do :; done ;;
  esac
done
SH
chmod +x "$stubs/sdkmanager"

# ── Stub: avdmanager helpers ──────────────────────────────────────────────────
make_avdmanager_absent() {
  cat > "$stubs/avdmanager" <<'SH'
#!/usr/bin/env bash
printf "avdmanager %s\n" "$*" >> "$LOG"
SH
  chmod +x "$stubs/avdmanager"
}

make_avdmanager_present() {
  local name="$1"
  cat > "$stubs/avdmanager" <<SH
#!/usr/bin/env bash
printf "avdmanager %s\n" "\$*" >> "\$LOG"
case "\$*" in
  *"list avd"*)  echo "$name" ;;
  *"create avd"*) printf "avdmanager create avd called unexpectedly\n" >> "\$LOG"; exit 1 ;;
esac
SH
  chmod +x "$stubs/avdmanager"
}

make_avdmanager_absent

# ── Stub: asdf (logs; reports java plugin+version already present) ────────────
mkdir -p "$T/fake-asdf-java/bin"
cat > "$T/fake-asdf-java/bin/java" <<'SH'
#!/usr/bin/env bash
case "$*" in *version*) printf 'openjdk version "21.0.3"\n' >&2 ;; esac
SH
chmod +x "$T/fake-asdf-java/bin/java"

cat > "$stubs/asdf" <<SH
#!/usr/bin/env bash
printf "asdf %s\n" "\$*" >> "\$LOG"
case "\$*" in
  "plugin list")    echo "java" ;;
  "list java")      echo "  openjdk-21" ;;
  "where java")     echo "$T/fake-asdf-java" ;;
esac
SH
chmod +x "$stubs/asdf"

# ── Stub: brew (logs; cask sets up cmdline-tools, no openjdk handling) ────────
# The cask dir is pre-populated with the sdkmanager stub so that after the main
# script copies it to $ANDROID_HOME/cmdline-tools/latest, that copy also logs.
CASK_TOOLS="$T/fake-brew/Caskroom/android-commandlinetools/14.0/cmdline-tools/bin"
mkdir -p "$CASK_TOOLS"
cp "$stubs/sdkmanager" "$CASK_TOOLS/sdkmanager"
cp "$stubs/avdmanager" "$CASK_TOOLS/avdmanager"

cat > "$stubs/brew" <<SH
#!/usr/bin/env bash
printf "brew %s\n" "\$*" >> "\$LOG"
case "\$*" in
  *"--prefix"*) echo "$T/fake-brew" ;;
esac
SH
chmod +x "$stubs/brew"

cat > "$stubs/curl" <<'SH'
#!/usr/bin/env bash
printf "curl %s\n" "$*" >> "$LOG"
SH
chmod +x "$stubs/curl"

cat > "$stubs/unzip" <<'SH'
#!/usr/bin/env bash
printf "unzip %s\n" "$*" >> "$LOG"
# Create stub cmdline-tools structure so the Linux mv step succeeds.
dest=""
prev=""
for arg in "$@"; do
  [ "$prev" = "-d" ] && dest="$arg"
  prev="$arg"
done
if [ -n "$dest" ]; then
  my_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  mkdir -p "$dest/cmdline-tools/bin"
  cp "$my_dir/sdkmanager" "$dest/cmdline-tools/bin/sdkmanager"
  cp "$my_dir/avdmanager" "$dest/cmdline-tools/bin/avdmanager"
fi
SH
chmod +x "$stubs/unzip"

cat > "$stubs/sudo" <<'SH'
#!/usr/bin/env bash
shift; "$@"
SH
chmod +x "$stubs/sudo"

export PATH="$stubs:/usr/bin:/bin"

# ── Test framework ────────────────────────────────────────────────────────────
pass=0 fail=0
check() {
  if [ "$2" = ok ]; then
    pass=$((pass + 1)); echo "ok   $1"
  else
    fail=$((fail + 1)); echo "FAIL $1"
  fi
}

# ── 1. --help exits 0 and shows flags ─────────────────────────────────────────
help_out=$("$SCRIPT" --help 2>&1)
for flag in "--check" "--api" "--build-tools" "--no-emulator" "--create-avd" "--device"; do
  echo "$help_out" | grep -q -- "$flag" \
    && check "--help documents $flag" ok \
    || check "--help documents $flag" bad
done

# ── 2. Missing asdf exits 1 with helpful message ──────────────────────────────
# Temporarily hide asdf from PATH.
rc=0; env PATH="/usr/bin:/bin" "$SCRIPT" >/dev/null 2>/tmp/asdf-err-$$ || rc=$?
[ "$rc" -eq 1 ] && check "missing asdf exits 1" ok || check "missing asdf exits 1" bad
grep -q 'install_asdf.sh' /tmp/asdf-err-$$ && check "missing asdf names install_asdf.sh" ok \
  || check "missing asdf names install_asdf.sh" bad
rm -f /tmp/asdf-err-$$

# ── 3. Unknown option exits 2 ─────────────────────────────────────────────────
rc=0; "$SCRIPT" --unknown-flag >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] && check "unknown option exits 2" ok || check "unknown option exits 2" bad

# ── 4. --create-avd + --no-emulator exits 2 ──────────────────────────────────
rc=0; "$SCRIPT" --create-avd phone_api36 --no-emulator >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] && check "--create-avd + --no-emulator exits 2" ok \
  || check "--create-avd + --no-emulator exits 2" bad

# ── 5. --check with nothing: MISSING, exits non-zero, read-only ───────────────
export HOME="$T/check-home" ANDROID_HOME="$T/check-sdk"
mkdir -p "$HOME"
: > "$log"
rc=0; "$SCRIPT" --check > "$T/check-out" 2>&1 || rc=$?
[ "$rc" -ne 0 ] && check "--check exits non-zero when SDK missing" ok \
  || check "--check exits non-zero when SDK missing" bad
grep -q 'MISSING' "$T/check-out" && check "--check prints MISSING lines" ok \
  || check "--check prints MISSING lines" bad
[ ! -d "$ANDROID_HOME" ] && check "--check is read-only (no dirs created)" ok \
  || check "--check is read-only (no dirs created)" bad

# ── 5. --check with fully stubbed SDK: OK, exits 0 ────────────────────────────
export HOME="$T/check2-home" ANDROID_HOME="$T/check2-sdk"
mkdir -p "$HOME" \
  "$ANDROID_HOME/cmdline-tools/latest/bin" \
  "$ANDROID_HOME/platform-tools" \
  "$ANDROID_HOME/emulator" \
  "$ANDROID_HOME/platforms/android-36" \
  "$ANDROID_HOME/build-tools/36.0.0" \
  "$ANDROID_HOME/system-images/android-36/google_apis/arm64-v8a"
# create adb and emulator as executables
touch "$ANDROID_HOME/platform-tools/adb" && chmod +x "$ANDROID_HOME/platform-tools/adb"
touch "$ANDROID_HOME/emulator/emulator"   && chmod +x "$ANDROID_HOME/emulator/emulator"
cp "$stubs/sdkmanager" "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
cp "$stubs/avdmanager" "$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager"
: > "$log"
rc=0; "$SCRIPT" --check > "$T/check2-out" 2>&1 || rc=$?
[ "$rc" -eq 0 ] && check "--check exits 0 when all components present" ok \
  || { check "--check exits 0 when all components present" bad; cat "$T/check2-out" >&2; }
grep -q 'OK' "$T/check2-out" && check "--check prints OK lines" ok \
  || check "--check prints OK lines" bad

# ── 6. Default run installs expected packages ─────────────────────────────────
export HOME="$T/run-home" ANDROID_HOME="$T/run-sdk"
mkdir -p "$HOME"
: > "$log"
"$SCRIPT" --api 36 --build-tools 36.0.0 > "$T/run-out" 2>&1
grep -q 'sdkmanager.*platform-tools' "$log"              && check "installs platform-tools" ok       || check "installs platform-tools" bad
grep -q 'sdkmanager.*platforms;android-36' "$log"        && check "installs platforms;android-36" ok  || check "installs platforms;android-36" bad
grep -q 'sdkmanager.*build-tools;36.0.0' "$log"          && check "installs build-tools;36.0.0" ok    || check "installs build-tools;36.0.0" bad
grep -q 'sdkmanager.*emulator' "$log"                    && check "installs emulator" ok              || check "installs emulator" bad
grep -q 'sdkmanager.*system-images;android-36;google_apis;arm64-v8a' "$log" \
  && check "installs arm64-v8a system-images" ok || check "installs arm64-v8a system-images" bad
grep -q 'android.studio\|android-studio' "$log" 2>/dev/null \
  && check "NEVER installs android-studio" bad   || check "NEVER installs android-studio" ok
grep -q 'asdf.*java\|asdf.*plugin' "$log" && check "JDK setup uses asdf" ok \
  || check "JDK setup uses asdf" bad
grep -q 'brew.*openjdk' "$log" 2>/dev/null \
  && check "JDK setup does NOT use brew openjdk" bad || check "JDK setup does NOT use brew openjdk" ok

# ── 7. --no-emulator omits emulator and system-images ─────────────────────────
export HOME="$T/no-emu-home" ANDROID_HOME="$T/no-emu-sdk"
mkdir -p "$HOME"
: > "$log"
"$SCRIPT" --no-emulator > "$T/no-emu-out" 2>&1
grep -q 'sdkmanager.*platform-tools' "$log" && check "--no-emulator still installs platform-tools" ok \
  || check "--no-emulator still installs platform-tools" bad
grep -q ' emulator' "$log" 2>/dev/null    && check "--no-emulator omits emulator" bad    || check "--no-emulator omits emulator" ok
grep -q 'system-images' "$log" 2>/dev/null && check "--no-emulator omits system-images" bad || check "--no-emulator omits system-images" ok

# ── 8. --create-avd calls avdmanager when AVD is absent ───────────────────────
make_avdmanager_absent
export HOME="$T/avd-home" ANDROID_HOME="$T/avd-sdk"
mkdir -p "$HOME"
: > "$log"
"$SCRIPT" --create-avd phone_api36 > "$T/avd-out" 2>&1
grep -q 'avdmanager.*create avd.*phone_api36' "$log" && check "--create-avd calls avdmanager" ok \
  || check "--create-avd calls avdmanager" bad

# ── 9. --create-avd skips when AVD already listed (idempotent) ────────────────
make_avdmanager_present phone_api36
export HOME="$T/avd2-home" ANDROID_HOME="$T/avd2-sdk"
mkdir -p "$HOME" \
  "$ANDROID_HOME/cmdline-tools/latest/bin" \
  "$ANDROID_HOME/platform-tools" \
  "$ANDROID_HOME/emulator" \
  "$ANDROID_HOME/platforms/android-36" \
  "$ANDROID_HOME/build-tools/36.0.0" \
  "$ANDROID_HOME/system-images/android-36/google_apis/arm64-v8a"
touch "$ANDROID_HOME/platform-tools/adb" && chmod +x "$ANDROID_HOME/platform-tools/adb"
touch "$ANDROID_HOME/emulator/emulator"   && chmod +x "$ANDROID_HOME/emulator/emulator"
cp "$stubs/sdkmanager" "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
cp "$stubs/avdmanager" "$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager"
: > "$log"
rc=0; "$SCRIPT" --create-avd phone_api36 > "$T/avd2-out" 2>&1 || rc=$?
[ "$rc" -eq 0 ] && check "--create-avd with present AVD exits 0" ok \
  || { check "--create-avd with present AVD exits 0" bad; cat "$T/avd2-out" >&2; }
grep -q 'avdmanager create avd' "$log" 2>/dev/null && check "--create-avd skips existing AVD" bad \
  || check "--create-avd skips existing AVD (idempotent)" ok

# ── 10. Re-run is idempotent: cask NOT re-downloaded when cmdline-tools exist ──
make_avdmanager_absent
export HOME="$T/idem-home" ANDROID_HOME="$T/idem-sdk"
mkdir -p "$HOME"
: > "$log"
"$SCRIPT" > /dev/null 2>&1   # first run

: > "$log"
"$SCRIPT" > /dev/null 2>&1   # second run (tools already installed)
grep -q 'brew.*android-commandlinetools' "$log" 2>/dev/null \
  && check "idempotent: cask NOT re-installed on second run" bad \
  || check "idempotent: cask NOT re-installed on second run" ok

# ── 11. sdkmanager --licenses failure exits non-zero ─────────────────────────
cat > "$T/sdkm-lic-fail" <<'SH'
#!/usr/bin/env bash
printf "sdkmanager %s\n" "$*" >> "$LOG"
case "$*" in *--licenses*) exit 1 ;; esac
SH
chmod +x "$T/sdkm-lic-fail"
export HOME="$T/lic-home" ANDROID_HOME="$T/lic-sdk"
mkdir -p "$HOME" "$ANDROID_HOME/cmdline-tools/latest/bin"
cp "$T/sdkm-lic-fail" "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
cp "$stubs/avdmanager" "$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager"
: > "$log"
rc=0; "$SCRIPT" --no-emulator > "$T/lic-out" 2>&1 || rc=$?
[ "$rc" -ne 0 ] && check "sdkmanager --licenses failure exits non-zero" ok \
  || { check "sdkmanager --licenses failure exits non-zero" bad; cat "$T/lic-out" >&2; }

# ── 12. phone.1 not false-matched by phoneX1 (regex → fixed-string) ──────────
cat > "$T/avdm-phoneX1" <<'SH'
#!/usr/bin/env bash
printf "avdmanager %s\n" "$*" >> "$LOG"
case "$*" in *"list avd"*) echo "phoneX1" ;; esac
SH
chmod +x "$T/avdm-phoneX1"
export HOME="$T/avd3-home" ANDROID_HOME="$T/avd3-sdk"
mkdir -p "$HOME" "$ANDROID_HOME/cmdline-tools/latest/bin"
cp "$stubs/sdkmanager" "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
cp "$T/avdm-phoneX1" "$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager"
: > "$log"
rc=0; "$SCRIPT" --create-avd phone.1 > "$T/avd3-out" 2>&1 || rc=$?
[ "$rc" -eq 0 ] && check "phone.1 not false-matched by phoneX1 (exits 0)" ok \
  || { check "phone.1 not false-matched by phoneX1 (exits 0)" bad; cat "$T/avd3-out" >&2; }
grep -q 'avdmanager.*create avd.*phone\.1' "$log" \
  && check "phone.1 creates AVD (not skipped by phoneX1)" ok \
  || { check "phone.1 creates AVD (not skipped by phoneX1)" bad; cat "$T/avd3-out" >&2; }

# ── 13. Linux x86_64: uses linux cmdline-tools URL and ~/Android/Sdk default ──
cat > "$stubs/uname" <<'SH'
#!/usr/bin/env bash
case "$1" in -s) echo Linux ;; -m) echo x86_64 ;; *) echo Unknown ;; esac
SH
chmod +x "$stubs/uname"
export HOME="$T/linux-home"
unset ANDROID_HOME
mkdir -p "$HOME"
: > "$log"
rc=0; "$SCRIPT" --no-emulator > "$T/linux-out" 2>&1 || rc=$?
grep -q 'curl.*commandlinetools-linux' "$log" \
  && check "Linux: uses linux cmdline-tools URL" ok \
  || { check "Linux: uses linux cmdline-tools URL" bad; cat "$log" >&2; }
[ -d "$T/linux-home/Android/Sdk/cmdline-tools" ] \
  && check "Linux: defaults ANDROID_HOME to ~/Android/Sdk" ok \
  || check "Linux: defaults ANDROID_HOME to ~/Android/Sdk" bad
[ "$rc" -eq 0 ] && check "Linux: script exits 0" ok \
  || { check "Linux: script exits 0" bad; cat "$T/linux-out" >&2; }
# Restore macOS arm64 uname
cat > "$stubs/uname" <<'SH'
#!/usr/bin/env bash
case "$1" in -s) echo Darwin ;; -m) echo arm64 ;; *) echo Unknown ;; esac
SH
chmod +x "$stubs/uname"

# ── 14. .zshenv: custom ANDROID_HOME in .zshenv.local wins over default ───────
ZHOME="$T/zenv-home"
CUSTOM_SDK="$T/custom-android-sdk"
mkdir -p "$ZHOME" \
  "$CUSTOM_SDK/cmdline-tools/latest/bin" \
  "$CUSTOM_SDK/platform-tools" \
  "$CUSTOM_SDK/emulator"
# Default SDK also exists; the custom one must win.
DEFAULT_SDK="$ZHOME/Library/Android/sdk"
mkdir -p "$DEFAULT_SDK/cmdline-tools/latest/bin" \
  "$DEFAULT_SDK/platform-tools" \
  "$DEFAULT_SDK/emulator"
printf 'export ANDROID_HOME="%s"\n' "$CUSTOM_SDK" > "$ZHOME/.zshenv.local"
PATH_OUT=$(HOME="$ZHOME" bash -c "unset ANDROID_HOME; . '$ROOT/.zshenv'; echo \"\$PATH\"")
echo "$PATH_OUT" | grep -q "$CUSTOM_SDK/platform-tools" \
  && check ".zshenv local ANDROID_HOME: custom platform-tools in PATH" ok \
  || check ".zshenv local ANDROID_HOME: custom platform-tools in PATH" bad
echo "$PATH_OUT" | grep -q "$CUSTOM_SDK/cmdline-tools/latest/bin" \
  && check ".zshenv local ANDROID_HOME: custom cmdline-tools in PATH" ok \
  || check ".zshenv local ANDROID_HOME: custom cmdline-tools in PATH" bad
echo "$PATH_OUT" | grep -q "$CUSTOM_SDK/emulator" \
  && check ".zshenv local ANDROID_HOME: custom emulator in PATH" ok \
  || check ".zshenv local ANDROID_HOME: custom emulator in PATH" bad
echo "$PATH_OUT" | grep -q "$DEFAULT_SDK/platform-tools" \
  && check ".zshenv local ANDROID_HOME: default platform-tools NOT in PATH" bad \
  || check ".zshenv local ANDROID_HOME: default platform-tools NOT in PATH" ok

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
