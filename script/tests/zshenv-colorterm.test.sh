#!/usr/bin/env bash
# .zshenv exports COLORTERM=truecolor for 256color, direct, and modern terminals when COLORTERM is unset,
# preserves an already-set COLORTERM, and leaves COLORTERM unset for dumb, basic, or empty TERM values.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
ZSHENV="$ROOT/.zshenv"

PASS=0
FAIL=0

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home"

if command -v zsh >/dev/null 2>&1; then
  SHELL_CMD=(zsh -f)
else
  SHELL_CMD=(sh)
fi

run_zshenv() {
  local term_mode=$1 term_val=$2 prog_val=$3 color_mode=$4 color_val=$5
  local -a env_args=(env -i "HOME=$TMP/home" "PATH=$PATH")
  if [ "$term_mode" = "set" ]; then
    env_args+=("TERM=$term_val")
  fi
  if [ -n "$prog_val" ]; then
    env_args+=("TERM_PROGRAM=$prog_val")
  fi
  if [ "$color_mode" = "set" ]; then
    env_args+=("COLORTERM=$color_val")
  fi
  # Read COLORTERM from a child sh so we verify export, not just shell-local assignment.
  # shellcheck disable=SC2016
  "${env_args[@]}" "${SHELL_CMD[@]}" -c '. "$1"; sh -c '\''printf "%s" "${COLORTERM-__UNSET__}"'\''' _ "$ZSHENV"
}

assert_colorterm() {
  local label=$1 expected=$2 term_mode=$3 term_val=$4 prog_val=$5 color_mode=$6 color_val=$7
  local actual
  actual="$(run_zshenv "$term_mode" "$term_val" "$prog_val" "$color_mode" "$color_val")"
  if [ "$actual" = "$expected" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $label (expected '$expected', got '$actual')"
  fi
}

# Positive cases: 256color, direct, and modern truecolor terminals with unset COLORTERM.
assert_colorterm "TERM=xterm-256color sets truecolor" "truecolor" set "xterm-256color" "" unset ""
assert_colorterm "TERM=tmux-256color sets truecolor" "truecolor" set "tmux-256color" "" unset ""
assert_colorterm "TERM=screen-256color sets truecolor" "truecolor" set "screen-256color" "" unset ""
assert_colorterm "TERM=xterm-direct sets truecolor" "truecolor" set "xterm-direct" "" unset ""
assert_colorterm "TERM=xterm-kitty sets truecolor" "truecolor" set "xterm-kitty" "" unset ""
assert_colorterm "TERM=xterm-ghostty sets truecolor" "truecolor" set "xterm-ghostty" "" unset ""
assert_colorterm "TERM=wezterm sets truecolor" "truecolor" set "wezterm" "" unset ""
assert_colorterm "TERM=xterm TERM_PROGRAM=iTerm.app sets truecolor" "truecolor" set "xterm" "iTerm.app" unset ""
assert_colorterm "TERM=xterm TERM_PROGRAM=WezTerm sets truecolor" "truecolor" set "xterm" "WezTerm" unset ""

# Pre-set COLORTERM is never overwritten.
assert_colorterm "pre-set COLORTERM=24bit preserved for xterm-256color" "24bit" set "xterm-256color" "" set "24bit"
assert_colorterm "pre-set COLORTERM=yes preserved for xterm-kitty" "yes" set "xterm-kitty" "" set "yes"

# Negative cases: dumb, basic, empty, or unset TERM leaves COLORTERM unset.
assert_colorterm "TERM=dumb leaves COLORTERM unset" "__UNSET__" set "dumb" "" unset ""
assert_colorterm "TERM=dumb with inherited TERM_PROGRAM leaves COLORTERM unset" "__UNSET__" set "dumb" "ghostty" unset ""
assert_colorterm "empty TERM leaves COLORTERM unset" "__UNSET__" set "" "" unset ""
assert_colorterm "unset TERM leaves COLORTERM unset" "__UNSET__" unset "" "" unset ""
assert_colorterm "unset TERM with inherited TERM_PROGRAM leaves COLORTERM unset" "__UNSET__" unset "" "iTerm.app" unset ""
assert_colorterm "TERM=vt100 leaves COLORTERM unset" "__UNSET__" set "vt100" "" unset ""
assert_colorterm "TERM=xterm leaves COLORTERM unset" "__UNSET__" set "xterm" "" unset ""

echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
