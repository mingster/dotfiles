#!/usr/bin/env bash
# Android SDK setup (without Android Studio) for macOS and Linux agent hosts.
# Usage: setup-android-sdk.sh [OPTIONS]
#   -h, --help              print this usage
#   --check                 read-only: verify java, ANDROID_HOME, sdkmanager, adb, etc.
#   --api N                 target Android API level (default: 36 or $ANDROID_API_LEVEL)
#   --build-tools VER       build-tools version (default: 36.0.0 or $ANDROID_BUILD_TOOLS)
#   --no-emulator           skip emulator and system-images (build/adb-only hosts)
#   --create-avd NAME       create an AVD if it does not already exist
#   --device ID             device type for --create-avd (default: pixel_7)
# Idempotent: each step checks before installing. ANDROID_HOME defaults to
# ~/Library/Android/sdk on macOS and ~/Android/Sdk on Linux.
set -euo pipefail

SCRIPT="${BASH_SOURCE[0]}"
print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "$SCRIPT"; }

# ── Argument parsing ──────────────────────────────────────────────────────────
API="${ANDROID_API_LEVEL:-36}"
BUILD_TOOLS="${ANDROID_BUILD_TOOLS:-36.0.0}"
CHECK_ONLY=0
NO_EMULATOR=0
CREATE_AVD=""
DEVICE="pixel_7"

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)   print_usage; exit 0 ;;
    --check)     CHECK_ONLY=1; shift ;;
    --api)       [ $# -ge 2 ] || { echo "setup-android-sdk: --api needs a value" >&2; exit 2; }
                 API="$2"; shift 2 ;;
    --build-tools) [ $# -ge 2 ] || { echo "setup-android-sdk: --build-tools needs a value" >&2; exit 2; }
                 BUILD_TOOLS="$2"; shift 2 ;;
    --no-emulator) NO_EMULATOR=1; shift ;;
    --create-avd) [ $# -ge 2 ] || { echo "setup-android-sdk: --create-avd needs a value" >&2; exit 2; }
                 CREATE_AVD="$2"; shift 2 ;;
    --device)   [ $# -ge 2 ] || { echo "setup-android-sdk: --device needs a value" >&2; exit 2; }
                 DEVICE="$2"; shift 2 ;;
    *)           echo "setup-android-sdk: unknown option: $1" >&2; print_usage >&2; exit 2 ;;
  esac
done

if [ -n "$CREATE_AVD" ] && [ "$NO_EMULATOR" -eq 1 ]; then
  echo "setup-android-sdk: --create-avd requires the emulator; cannot combine with --no-emulator" >&2
  exit 2
fi

# ── Platform detection ────────────────────────────────────────────────────────
OS="$(uname -s)"
ARCH="$(uname -m)"

case "$ARCH" in
  arm64|aarch64) ABI="arm64-v8a" ;;
  *)             ABI="x86_64" ;;
esac

if [ -z "${ANDROID_HOME:-}" ]; then
  case "$OS" in
    Darwin) ANDROID_HOME="$HOME/Library/Android/sdk" ;;
    *)      ANDROID_HOME="$HOME/Android/Sdk" ;;
  esac
fi
export ANDROID_HOME

SDKMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
AVDMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager"

# ── Java version helper ───────────────────────────────────────────────────────
java_major() {
  local ver
  ver=$(java -version 2>&1 | head -1) || return 1
  case "$ver" in
    *\"1.*)  echo "${ver#*\"1.}" | cut -d. -f1 ;;
    *\"*)    echo "${ver#*\"}" | cut -d. -f1 ;;
    *)       return 1 ;;
  esac
}

java_ok() {
  command -v java >/dev/null 2>&1 || return 1
  local maj
  maj=$(java_major 2>/dev/null) || return 1
  [ "$maj" -ge 17 ] 2>/dev/null
}

# ── --check mode ──────────────────────────────────────────────────────────────
if [ "$CHECK_ONLY" -eq 1 ]; then
  missing=0
  report() {
    local label=$1; shift
    if "$@" >/dev/null 2>&1; then
      printf 'OK     %s\n' "$label"
    else
      printf 'MISSING %s\n' "$label"
      missing=1
    fi
  }
  java_ok_check() { java_ok; }
  report "java >= 17"           java_ok_check
  report "ANDROID_HOME exists"  test -d "$ANDROID_HOME"
  report "sdkmanager"           test -x "$SDKMANAGER"
  report "avdmanager"           test -x "$AVDMANAGER"
  report "adb"                  test -x "$ANDROID_HOME/platform-tools/adb"
  if [ "$NO_EMULATOR" -eq 0 ]; then
    report "emulator"           test -x "$ANDROID_HOME/emulator/emulator"
  fi
  report "platforms;android-${API}"   test -d "$ANDROID_HOME/platforms/android-${API}"
  report "build-tools;${BUILD_TOOLS}" test -d "$ANDROID_HOME/build-tools/${BUILD_TOOLS}"
  if [ "$NO_EMULATOR" -eq 0 ]; then
    report "system-images;android-${API};google_apis;${ABI}" \
      test -d "$ANDROID_HOME/system-images/android-${API}/google_apis/${ABI}"
  fi
  exit "$missing"
fi

# ── JDK install via asdf ──────────────────────────────────────────────────────
if ! command -v asdf >/dev/null 2>&1; then
  echo "setup-android-sdk: asdf not found; run script/install_asdf.sh first" >&2
  exit 1
fi

asdf plugin list 2>/dev/null | grep -q '^java$' \
  || asdf plugin add java https://github.com/halcyon/asdf-java.git

asdf list java 2>/dev/null | tr -d ' *' | grep -qx 'openjdk-21' \
  || asdf install java openjdk-21

asdf set -u java openjdk-21

if [ "$OS" = "Darwin" ]; then
  grep -qF 'java_macos_integration_enable=yes' "$HOME/.asdfrc" 2>/dev/null \
    || echo 'java_macos_integration_enable=yes' >> "$HOME/.asdfrc"
fi

JAVA_HOME="$(asdf where java)"
export JAVA_HOME
PATH="$JAVA_HOME/bin:$PATH"
export PATH

# ── Android cmdline-tools install ─────────────────────────────────────────────
if [ ! -x "$SDKMANAGER" ]; then
  echo "setup-android-sdk: installing Android cmdline-tools into $ANDROID_HOME..."
  mkdir -p "$ANDROID_HOME/cmdline-tools"

  case "$OS" in
    Darwin)
      brew install --cask android-commandlinetools
      CASK_DIR="$(brew --prefix)/Caskroom/android-commandlinetools"
      # Find the installed version directory.
      CASK_VER_DIR="$(find "$CASK_DIR" -maxdepth 1 -mindepth 1 -type d | head -1)"
      if [ -z "$CASK_VER_DIR" ]; then
        echo "setup-android-sdk: cannot find android-commandlinetools cask dir under $CASK_DIR" >&2
        exit 1
      fi
      SRC_DIR="$CASK_VER_DIR/cmdline-tools"
      if [ ! -d "$SRC_DIR" ]; then
        # Older cask layout has an extra level.
        SRC_DIR="$(find "$CASK_VER_DIR" -type d -name 'cmdline-tools' | head -1)"
      fi
      if [ -z "$SRC_DIR" ] || [ ! -d "$SRC_DIR" ]; then
        echo "setup-android-sdk: cannot locate cmdline-tools under $CASK_VER_DIR" >&2
        exit 1
      fi
      rm -rf "$ANDROID_HOME/cmdline-tools/latest"
      cp -a "$SRC_DIR/." "$ANDROID_HOME/cmdline-tools/latest/"
      ;;
    Linux)
      # Default URL; override with ANDROID_CMDTOOLS_URL to pin a build number.
      # The build number in this URL changes with each SDK release; update it
      # periodically or set ANDROID_CMDTOOLS_URL in the environment.
      _DEFAULT_ARCH="linux"
      ANDROID_CMDTOOLS_URL="${ANDROID_CMDTOOLS_URL:-https://dl.google.com/android/repository/commandlinetools-${_DEFAULT_ARCH}-11076708_latest.zip}"
      _TMP="$(mktemp -d)"
      trap 'rm -rf "$_TMP"' EXIT
      echo "setup-android-sdk: downloading cmdline-tools..."
      curl -fsSL -o "$_TMP/cmdline-tools.zip" "$ANDROID_CMDTOOLS_URL"
      unzip -q "$_TMP/cmdline-tools.zip" -d "$_TMP/extracted"
      rm -rf "$ANDROID_HOME/cmdline-tools/latest"
      mv "$_TMP/extracted/cmdline-tools" "$ANDROID_HOME/cmdline-tools/latest"
      ;;
    *)
      echo "setup-android-sdk: unsupported OS $OS" >&2
      exit 1
      ;;
  esac
fi

# ── Accept SDK licenses ───────────────────────────────────────────────────────
echo "setup-android-sdk: accepting SDK licenses..."
set +o pipefail
lic_rc=0
yes 2>/dev/null | "$SDKMANAGER" --sdk_root="$ANDROID_HOME" --licenses >/dev/null 2>&1 || lic_rc=$?
set -o pipefail
[ "$lic_rc" -eq 0 ] || { echo "setup-android-sdk: sdkmanager --licenses failed (exit $lic_rc)" >&2; exit "$lic_rc"; }

# ── Install SDK packages ───────────────────────────────────────────────────────
packages=(
  "platform-tools"
  "platforms;android-${API}"
  "build-tools;${BUILD_TOOLS}"
)
if [ "$NO_EMULATOR" -eq 0 ]; then
  packages+=(
    "emulator"
    "system-images;android-${API};google_apis;${ABI}"
  )
fi

echo "setup-android-sdk: installing SDK packages..."
"$SDKMANAGER" --sdk_root="$ANDROID_HOME" "${packages[@]}"

# ── Create AVD ────────────────────────────────────────────────────────────────
if [ -n "$CREATE_AVD" ]; then
  if "$AVDMANAGER" list avd -c 2>/dev/null | grep -F -x -q -- "$CREATE_AVD"; then
    echo "setup-android-sdk: AVD '${CREATE_AVD}' already exists, skipping"
  else
    echo "setup-android-sdk: creating AVD '${CREATE_AVD}'..."
    echo "no" | "$AVDMANAGER" create avd \
      --name "$CREATE_AVD" \
      --package "system-images;android-${API};google_apis;${ABI}" \
      --device "$DEVICE"
  fi
fi

echo "setup-android-sdk: done. ANDROID_HOME=$ANDROID_HOME"
