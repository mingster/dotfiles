#!/usr/bin/env bash
# .zshenv ensures /opt/homebrew/bin and /usr/local/bin are in PATH (when present)
# before user bins and ~/.asdf/shims so non-interactive SSH sessions resolve asdf cleanly.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
ZSHENV="$ROOT/.zshenv"

PASS=0
FAIL=0

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

HOME_DIR="$TMP/home"
mkdir -p "$HOME_DIR/.asdf/shims" "$HOME_DIR/.bun/bin" "$HOME_DIR/.grok/bin" "$TMP/zdotdir"
ln -s "$ZSHENV" "$TMP/zdotdir/.zshenv"

if command -v zsh >/dev/null 2>&1; then
  HAS_ZSH=1
else
  HAS_ZSH=0
fi

pass() { PASS=$((PASS + 1)); }
fail() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1"
}

path_index() {
  local path_val=$1 needle=$2 idx=0 entry
  local IFS=:
  for entry in $path_val; do
    idx=$((idx + 1))
    if [ "$entry" = "$needle" ]; then
      printf '%d' "$idx"
      return 0
    fi
  done
  printf '0'
}

path_count() {
  local path_val=$1 needle=$2 count=0 entry
  local IFS=:
  for entry in $path_val; do
    if [ "$entry" = "$needle" ]; then
      count=$((count + 1))
    fi
  done
  printf '%d' "$count"
}

assert_eq() {
  local label=$1 expected=$2 actual=$3
  if [ "$actual" = "$expected" ]; then
    pass
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_before() {
  local label=$1 path_val=$2 first=$3 second=$4 i1 i2
  i1="$(path_index "$path_val" "$first")"
  i2="$(path_index "$path_val" "$second")"
  if [ "$i1" -gt 0 ] && [ "$i2" -gt 0 ] && [ "$i1" -lt "$i2" ]; then
    pass
  else
    fail "$label (expected '$first' [$i1] before '$second' [$i2] in PATH='$path_val')"
  fi
}

run_sourced_path() {
  local init_path=$1 home_override=${2:-$HOME_DIR}
  if [ "$HAS_ZSH" -eq 1 ]; then
    # shellcheck disable=SC2016
    env -i HOME="$home_override" PATH="$init_path" zsh -f -c '. "$1"; sh -c '\''printf "%s" "$PATH"'\''' _ "$ZSHENV"
  else
    # shellcheck disable=SC2016
    env -i HOME="$home_override" PATH="$init_path" sh -c '. "$1"; sh -c '\''printf "%s" "$PATH"'\''' _ "$ZSHENV"
  fi
}

run_zdotdir_path() {
  local init_path=$1 home_override=${2:-$HOME_DIR}
  # shellcheck disable=SC2016
  env -i HOME="$home_override" ZDOTDIR="$TMP/zdotdir" PATH="$init_path" zsh -c 'sh -c '\''printf "%s" "$PATH"'\'''
}

check_path_layout() {
  local mode=$1 path_val=$2
  local checked_any=0

  if [ -d /opt/homebrew/bin ]; then
    checked_any=1
    assert_eq "$mode: /opt/homebrew/bin present once" "1" "$(path_count "$path_val" "/opt/homebrew/bin")"
    assert_before "$mode: shims ahead of /opt/homebrew/bin" "$path_val" "$HOME_DIR/.asdf/shims" "/opt/homebrew/bin"
    assert_before "$mode: ~/.bun/bin ahead of /opt/homebrew/bin" "$path_val" "$HOME_DIR/.bun/bin" "/opt/homebrew/bin"
    assert_before "$mode: ~/.grok/bin ahead of /opt/homebrew/bin" "$path_val" "$HOME_DIR/.grok/bin" "/opt/homebrew/bin"
    assert_before "$mode: /opt/homebrew/bin ahead of /usr/bin" "$path_val" "/opt/homebrew/bin" "/usr/bin"
  else
    assert_eq "$mode: absent /opt/homebrew/bin not added" "0" "$(path_count "$path_val" "/opt/homebrew/bin")"
  fi

  if [ -d /usr/local/bin ]; then
    checked_any=1
    assert_eq "$mode: /usr/local/bin present once" "1" "$(path_count "$path_val" "/usr/local/bin")"
    assert_before "$mode: shims ahead of /usr/local/bin" "$path_val" "$HOME_DIR/.asdf/shims" "/usr/local/bin"
    assert_before "$mode: ~/.bun/bin ahead of /usr/local/bin" "$path_val" "$HOME_DIR/.bun/bin" "/usr/local/bin"
    assert_before "$mode: ~/.grok/bin ahead of /usr/local/bin" "$path_val" "$HOME_DIR/.grok/bin" "/usr/local/bin"
    assert_before "$mode: /usr/local/bin ahead of /usr/bin" "$path_val" "/usr/local/bin" "/usr/bin"
  else
    assert_eq "$mode: absent /usr/local/bin not added" "0" "$(path_count "$path_val" "/usr/local/bin")"
  fi

  if [ -d /opt/homebrew/bin ] && [ -d /usr/local/bin ]; then
    assert_before "$mode: /opt/homebrew/bin ahead of /usr/local/bin" "$path_val" "/opt/homebrew/bin" "/usr/local/bin"
  fi

  if [ "$checked_any" -eq 0 ]; then
    fail "$mode: neither /opt/homebrew/bin nor /usr/local/bin exists on host"
  fi
}

# 1. Clean minimal SSH PATH=/usr/bin:/bin (sourced and real non-interactive zsh -c via ZDOTDIR).
check_path_layout "sourced" "$(run_sourced_path "/usr/bin:/bin")"
if [ "$HAS_ZSH" -eq 1 ]; then
  check_path_layout "zsh -c" "$(run_zdotdir_path "/usr/bin:/bin")"
fi

# 2. Deduplication when PATH already contains Homebrew or /usr/local/bin.
if [ -d /opt/homebrew/bin ]; then
  dedup_hb="$(run_sourced_path "/usr/bin:/bin:/opt/homebrew/bin")"
  assert_eq "dedup /opt/homebrew/bin" "1" "$(path_count "$dedup_hb" "/opt/homebrew/bin")"
fi
if [ -d /usr/local/bin ]; then
  dedup_ul="$(run_sourced_path "/usr/bin:/bin:/usr/local/bin")"
  assert_eq "dedup /usr/local/bin" "1" "$(path_count "$dedup_ul" "/usr/local/bin")"
fi

# 3. Custom PATH prepended in ~/.zshenv.local beats Homebrew/local bin while toolchains still win.
LOCAL_HOME="$TMP/local-home"
CUSTOM_BIN="$TMP/custom-bin"
mkdir -p "$LOCAL_HOME/.asdf/shims" "$LOCAL_HOME/.bun/bin" "$CUSTOM_BIN"
# shellcheck disable=SC2016
printf 'PATH="%s:$PATH"\nexport PATH\n' "$CUSTOM_BIN" >"$LOCAL_HOME/.zshenv.local"
local_path="$(run_sourced_path "/usr/bin:/bin" "$LOCAL_HOME")"
assert_before "shims ahead of .zshenv.local custom bin" "$local_path" "$LOCAL_HOME/.asdf/shims" "$CUSTOM_BIN"
assert_before "bun ahead of .zshenv.local custom bin" "$local_path" "$LOCAL_HOME/.bun/bin" "$CUSTOM_BIN"
if [ -d /opt/homebrew/bin ]; then
  assert_before ".zshenv.local custom bin ahead of /opt/homebrew/bin" "$local_path" "$CUSTOM_BIN" "/opt/homebrew/bin"
fi
if [ -d /usr/local/bin ]; then
  assert_before ".zshenv.local custom bin ahead of /usr/local/bin" "$local_path" "$CUSTOM_BIN" "/usr/local/bin"
fi

# 4. End-to-end asdf shim invocation when Homebrew/local asdf exists on host.
expected_asdf=""
if [ -x /opt/homebrew/bin/asdf ]; then
  expected_asdf="/opt/homebrew/bin/asdf"
elif [ -x /usr/local/bin/asdf ]; then
  expected_asdf="/usr/local/bin/asdf"
fi
if [ -n "$expected_asdf" ]; then
  cat >"$HOME_DIR/.asdf/shims/fake-py" <<'SHIM'
#!/usr/bin/env bash
exec asdf --version
SHIM
  chmod +x "$HOME_DIR/.asdf/shims/fake-py"
  if [ "$HAS_ZSH" -eq 1 ]; then
    # shellcheck disable=SC2016
    asdf_found="$(env -i HOME="$HOME_DIR" ZDOTDIR="$TMP/zdotdir" PATH=/usr/bin:/bin zsh -c 'command -v asdf' 2>/dev/null || true)"
    shim_rc=0
    env -i HOME="$HOME_DIR" ZDOTDIR="$TMP/zdotdir" PATH=/usr/bin:/bin zsh -c 'fake-py' >/dev/null 2>&1 || shim_rc=$?
  else
    # shellcheck disable=SC2016
    asdf_found="$(env -i HOME="$HOME_DIR" PATH=/usr/bin:/bin sh -c '. "$1"; command -v asdf' _ "$ZSHENV" 2>/dev/null || true)"
    shim_rc=0
    # shellcheck disable=SC2016
    env -i HOME="$HOME_DIR" PATH=/usr/bin:/bin sh -c '. "$1"; fake-py' _ "$ZSHENV" >/dev/null 2>&1 || shim_rc=$?
  fi
  assert_eq "non-interactive zsh resolves asdf" "$expected_asdf" "$asdf_found"
  assert_eq "asdf shim executes asdf cleanly" "0" "$shim_rc"
fi

echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
