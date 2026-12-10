#!/usr/bin/env bash
# Tests that the default (no DOTFILES_FULL) install path excludes workstation-only tools.
# Uses static analysis: verifies that each excluded keyword only appears inside DOTFILES_FULL blocks.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok: $1"; }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }

# in_full_guard FILE KEYWORD: exit 0 when every non-comment mention of KEYWORD is inside a DOTFILES_FULL block.
in_full_guard() {
  python3 -c "
import sys
lines = open(sys.argv[1]).read().split('\n')
kw, depth, full_depth = sys.argv[2], 0, 0
for line in lines:
    s = line.strip()
    if s.startswith('if '):
        depth += 1
        if 'DOTFILES_FULL' in s:
            full_depth = depth
    elif s.rstrip(';') == 'fi':
        if full_depth == depth:
            full_depth = 0
        depth -= 1
    if kw in s and not s.startswith('#') and full_depth == 0:
        print('line:', line.rstrip(), file=sys.stderr)
        sys.exit(1)
sys.exit(0)
" "$1" "$2"
}

# install.sh: desktop setup scripts must be inside a DOTFILES_FULL block
for item in setup-claude-desktop setup-obsidian setup-vscode setup-zed; do
  if grep -q "$item" "$root/install.sh"; then
    if in_full_guard "$root/install.sh" "$item"; then
      ok "install.sh: $item is gated by DOTFILES_FULL"
    else
      bad "install.sh: $item is called outside DOTFILES_FULL"
    fi
  else
    bad "install.sh: $item not found (removed instead of gated)"
  fi
done

# mac/system_setup.sh: workstation packages must be inside a DOTFILES_FULL block
for item in 'install --cask kitty' 'lazygit' 'font-hack-nerd-font' 'install_java_dev' 'install_zed' 'install tmux' 'starship' 'mas ' 'install_my_software'; do
  script="$root/mac/system_setup.sh"
  if grep -q "$item" "$script"; then
    if in_full_guard "$script" "$item"; then
      ok "mac/system_setup.sh: '$item' is gated by DOTFILES_FULL"
    else
      bad "mac/system_setup.sh: '$item' is called outside DOTFILES_FULL"
    fi
  else
    bad "mac/system_setup.sh: '$item' not found (removed instead of gated)"
  fi
done

# mac/system_setup.sh: agent team packages remain in the default path
for item in 'jq' 'shellcheck' 'install_asdf' 'install_node' 'install_claude'; do
  script="$root/mac/system_setup.sh"
  grep -q "$item" "$script" || { bad "mac/system_setup.sh: agent tool '$item' missing from default path"; continue; }
  # Must NOT be gated (i.e., appears outside DOTFILES_FULL)
  if python3 -c "
import sys
lines = open(sys.argv[1]).read().split('\n')
kw, depth, full_depth = sys.argv[2], 0, 0
for line in lines:
    s = line.strip()
    if s.startswith('if '):
        depth += 1
        if 'DOTFILES_FULL' in s:
            full_depth = depth
    elif s.rstrip(';') == 'fi':
        if full_depth == depth:
            full_depth = 0
        depth -= 1
    if kw in s and not s.startswith('#') and full_depth == 0:
        sys.exit(0)
sys.exit(1)
" "$script" "$item"; then
    ok "mac/system_setup.sh: '$item' present in default path"
  else
    bad "mac/system_setup.sh: '$item' absent from default path (accidentally gated?)"
  fi
done

# setup-cursor.sh: app install must be inside DOTFILES_FULL
for item in 'brew install --cask cursor' 'cursor.com/install'; do
  if grep -q "$item" "$root/script/setup-cursor.sh"; then
    if in_full_guard "$root/script/setup-cursor.sh" "$item"; then
      ok "setup-cursor.sh: '$item' is gated by DOTFILES_FULL"
    else
      bad "setup-cursor.sh: '$item' is called outside DOTFILES_FULL"
    fi
  else
    bad "setup-cursor.sh: '$item' not found (removed instead of gated)"
  fi
done

# setup-orca.sh: orca CLI install is present for the agent team
grep -q 'stablyai/orca' "$root/script/setup-orca.sh" && ok "setup-orca.sh: orca CLI install present" || bad "setup-orca.sh: missing orca CLI install"

# setup-orca.sh: has a linux* case so it doesn't silently skip the branch on Linux
grep -q 'linux\*)' "$root/script/setup-orca.sh" && ok "setup-orca.sh: linux* branch present" || bad "setup-orca.sh: missing linux* branch (clean Linux host falls through)"

# setup-check.sh: orca CLI check is platform-aware (not an unconditional 'report ... orca')
if grep -qE "^\s*report 'orca CLI'" "$root/script/setup-check.sh"; then
  bad "setup-check.sh: unconditional 'report orca CLI' would fail on clean Linux hosts"
else
  ok "setup-check.sh: orca CLI check is platform-gated"
fi

# arch/system_setup.sh: yay must be gated behind DOTFILES_FULL (builds from AUR, not needed for slim agent setup)
arch_script="$root/arch/system_setup.sh"
if grep -q 'yay' "$arch_script"; then
  if in_full_guard "$arch_script" 'yay'; then
    ok "arch/system_setup.sh: 'yay' is gated by DOTFILES_FULL"
  else
    bad "arch/system_setup.sh: 'yay' is called outside DOTFILES_FULL (slim install must not build AUR helper)"
  fi
else
  bad "arch/system_setup.sh: 'yay' not found (removed instead of gated)"
fi

# arch/system_setup.sh: must not contain the cplazygit typo
if grep -q 'cplazygit' "$arch_script"; then
  bad "arch/system_setup.sh: contains 'cplazygit' typo (should be 'cp lazygit')"
else
  ok "arch/system_setup.sh: no 'cplazygit' typo present"
fi

# arch/system_setup.sh: workstation packages must be inside a DOTFILES_FULL block
for item in 'starship' 'tmux' 'kitty' 'fzf' 'lazygit' 'install_java_dev' 'install_zed'; do
  script="$root/arch/system_setup.sh"
  if grep -q "$item" "$script"; then
    if in_full_guard "$script" "$item"; then
      ok "arch/system_setup.sh: '$item' is gated by DOTFILES_FULL"
    else
      bad "arch/system_setup.sh: '$item' is called outside DOTFILES_FULL"
    fi
  else
    bad "arch/system_setup.sh: '$item' not found (removed instead of gated)"
  fi
done

# arch/system_setup.sh: agent team packages remain in the default path
for item in 'github-cli' 'shellcheck' 'jq' 'install_asdf' 'install_node' 'install_claude'; do
  script="$root/arch/system_setup.sh"
  grep -q "$item" "$script" || { bad "arch/system_setup.sh: agent tool '$item' missing from default path"; continue; }
  if python3 -c "
import sys
lines = open(sys.argv[1]).read().split('\n')
kw, depth, full_depth = sys.argv[2], 0, 0
for line in lines:
    s = line.strip()
    if s.startswith('if '):
        depth += 1
        if 'DOTFILES_FULL' in s:
            full_depth = depth
    elif s.rstrip(';') == 'fi':
        if full_depth == depth:
            full_depth = 0
        depth -= 1
    if kw in s and not s.startswith('#') and full_depth == 0:
        sys.exit(0)
sys.exit(1)
" "$script" "$item"; then
    ok "arch/system_setup.sh: '$item' present in default path"
  else
    bad "arch/system_setup.sh: '$item' absent from default path (accidentally gated?)"
  fi
done

# debian/system_setup.sh: workstation packages must be inside a DOTFILES_FULL block
for item in 'starship' 'tmux' 'kitty' 'fzf' 'lazygit' 'install_java_dev' 'install_zed'; do
  script="$root/debian/system_setup.sh"
  if grep -q "$item" "$script"; then
    if in_full_guard "$script" "$item"; then
      ok "debian/system_setup.sh: '$item' is gated by DOTFILES_FULL"
    else
      bad "debian/system_setup.sh: '$item' is called outside DOTFILES_FULL"
    fi
  else
    bad "debian/system_setup.sh: '$item' not found (removed instead of gated)"
  fi
done

# debian/system_setup.sh: agent team packages remain in the default path
for item in 'jq' 'shellcheck' 'install_asdf' 'install_node' 'install_claude'; do
  script="$root/debian/system_setup.sh"
  grep -q "$item" "$script" || { bad "debian/system_setup.sh: agent tool '$item' missing from default path"; continue; }
  if python3 -c "
import sys
lines = open(sys.argv[1]).read().split('\n')
kw, depth, full_depth = sys.argv[2], 0, 0
for line in lines:
    s = line.strip()
    if s.startswith('if '):
        depth += 1
        if 'DOTFILES_FULL' in s:
            full_depth = depth
    elif s.rstrip(';') == 'fi':
        if full_depth == depth:
            full_depth = 0
        depth -= 1
    if kw in s and not s.startswith('#') and full_depth == 0:
        sys.exit(0)
sys.exit(1)
" "$script" "$item"; then
    ok "debian/system_setup.sh: '$item' present in default path"
  else
    bad "debian/system_setup.sh: '$item' absent from default path (accidentally gated?)"
  fi
done


# install.sh: setup-orca.sh must appear BEFORE setup-claude-code.sh so setup-agent-skills.sh
# finds Orca installed on a fresh host.
# grep -v '[0-9]*:#' strips comment lines from numbered grep output (e.g. "128:# comment")
orca_line=$(grep -n 'setup-orca.sh' "$root/install.sh" | grep -v '[0-9]*:#' | grep -v 'DOTFILES_FULL' | head -1 | cut -d: -f1)
claude_line=$(grep -n 'setup-claude-code.sh' "$root/install.sh" | grep -v '[0-9]*:#' | grep -v 'DOTFILES_FULL' | head -1 | cut -d: -f1)
if [ -n "$orca_line" ] && [ -n "$claude_line" ] && [ "$orca_line" -lt "$claude_line" ]; then
  ok "install.sh: setup-orca.sh (line $orca_line) runs before setup-claude-code.sh (line $claude_line)"
else
  bad "install.sh: setup-orca.sh must run before setup-claude-code.sh (orca=${orca_line:-?} claude=${claude_line:-?})"
fi

# install.sh: Homebrew PATH re-sourced after mac/system_setup.sh (fresh Mac fix)
grep -q 'HOMEBREW_PREFIX' "$root/install.sh" \
  && grep -q 'shellenv' "$root/install.sh" \
  && ok "install.sh: sources brew shellenv via HOMEBREW_PREFIX fallback after system_setup" \
  || bad "install.sh: missing brew shellenv PATH fix after mac/system_setup.sh"

# setup-orca.sh: brew_bin resolved via HOMEBREW_PREFIX fallback when brew not on PATH
grep -q 'HOMEBREW_PREFIX' "$root/script/setup-orca.sh" \
  && ok "setup-orca.sh: has HOMEBREW_PREFIX fallback for brew_bin" \
  || bad "setup-orca.sh: missing HOMEBREW_PREFIX fallback (fresh Mac misses Orca install)"

# Runtime: setup-orca.sh invokes brew from HOMEBREW_PREFIX when brew is not on PATH
tmp_rt="$(mktemp -d)"
# shellcheck disable=SC2064
trap "rm -rf '$tmp_rt'" EXIT
export HOME="$tmp_rt/home"; mkdir -p "$HOME/.orca"
export HOMEBREW_PREFIX="$tmp_rt/fakehb"; mkdir -p "$HOMEBREW_PREFIX/bin"
brew_log="$tmp_rt/brew.log"
cat > "$HOMEBREW_PREFIX/bin/brew" << 'BREWEOF'
#!/bin/sh
echo "$@" >> "${BREW_CALL_LOG}"
case "$*" in
  "list --cask"*) exit 1 ;;
  *) exit 0 ;;
esac
BREWEOF
chmod +x "$HOMEBREW_PREFIX/bin/brew"
# Strip any real brew from PATH so only the fake one is reachable via HOMEBREW_PREFIX
safe_path=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v 'homebrew\|Homebrew\|linuxbrew' | tr '\n' ':' | sed 's/:$//')
BREW_CALL_LOG="$brew_log" OSTYPE="darwin23.0" PATH="$safe_path" \
  DOTFILES="$root" bash "$root/script/setup-orca.sh" > "$tmp_rt/orca.out" 2>&1
if grep -q 'stablyai/orca' "$brew_log" 2>/dev/null; then
  ok "setup-orca.sh: finds brew via HOMEBREW_PREFIX when brew is not on PATH"
else
  bad "setup-orca.sh: did not call fake brew via HOMEBREW_PREFIX (PATH=${safe_path})"
  sed 's/^/  /' "$tmp_rt/orca.out"
fi

# Runtime: setup-orca.sh exits 0, logs the skip message, and links presets.json
# when brew is absent from PATH, HOMEBREW_PREFIX, /opt/homebrew/bin, and /usr/local/bin.
# Only testable on ARM macOS where /usr/local/bin/brew is not present.
if [ "$(uname -m)" = "arm64" ] && [ ! -x /usr/local/bin/brew ]; then
  tmp_nb="$tmp_rt/no-brew-home"; mkdir -p "$tmp_nb/.orca"
  no_brew_prefix="$tmp_rt/empty-hb"; mkdir -p "$no_brew_prefix/bin"
  safe_path_nb=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v 'homebrew\|Homebrew\|linuxbrew' | tr '\n' ':' | sed 's/:$//')
  no_brew_out="$tmp_rt/no-brew.out"
  HOME="$tmp_nb" HOMEBREW_PREFIX="$no_brew_prefix" OSTYPE="darwin23.0" PATH="$safe_path_nb" \
    DOTFILES="$root" bash "$root/script/setup-orca.sh" > "$no_brew_out" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then
    ok "setup-orca.sh: exits 0 when brew absent everywhere"
  else
    bad "setup-orca.sh: exited $rc when brew absent everywhere (expected 0)"
    sed 's/^/  /' "$no_brew_out"
  fi
  if grep -q 'skipping Orca cask install' "$no_brew_out"; then
    ok "setup-orca.sh: logs skip message when brew absent everywhere"
  else
    bad "setup-orca.sh: missing skip message when brew absent everywhere"
    sed 's/^/  /' "$no_brew_out"
  fi
  if [ -L "$tmp_nb/.orca/presets.json" ]; then
    ok "setup-orca.sh: links presets.json when brew absent everywhere"
  else
    bad "setup-orca.sh: did not link presets.json when brew absent everywhere"
  fi
else
  ok "setup-orca.sh: brew-absent test skipped (not ARM or /usr/local/bin/brew present)"
fi

# setup-check.sh: sources orca-bin.sh so find_orca_bin is available on Darwin
grep -q 'orca-bin.sh' "$root/script/setup-check.sh" \
  && ok "setup-check.sh: sources orca-bin.sh" \
  || bad "setup-check.sh: does not source orca-bin.sh"

# setup-check.sh: uses find_orca_bin on Darwin (not bare command -v orca)
grep -q 'find_orca_bin' "$root/script/setup-check.sh" \
  && ok "setup-check.sh: uses find_orca_bin for Darwin Orca check" \
  || bad "setup-check.sh: missing find_orca_bin call"

echo "slim-install: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
