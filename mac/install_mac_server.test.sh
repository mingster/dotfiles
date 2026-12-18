#!/usr/bin/env bash
# Test that mac/install_mac_server.sh runs without prompts and sets up Sharing (#2652).
# Every command the script runs is a stub on a closed PATH, so the test never changes the host.
# Usage: bash mac/install_mac_server.test.sh
# Stub bodies are literal shell for the stub files, so they stay single quoted.
# shellcheck disable=SC2016
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
script="$root/mac/install_mac_server.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
stubs="$tmp/stubs"
tools="$tmp/tools"
log="$tmp/calls.log"
mkdir -p "$HOME" "$stubs" "$tools" "$tmp/dotfiles/script/lib"
cp "$root/script/lib/dotfiles-source.sh" "$tmp/dotfiles/script/lib/"

# Plain utilities the script needs. Anything else is missing, so a forgotten stub fails instead of running.
for t in bash sh cat grep sed awk mkdir touch dirname cut id rm tr head env basename sleep true ln; do
  ln -s "$(type -P "$t")" "$tools/$t"
done

stub() { # <name> <body>
  printf '#!/bin/sh\necho "%s $*" >>"%s"\n%s\n' "$1" "$log" "$2" >"$stubs/$1"
  chmod +x "$stubs/$1"
}
stub uname 'case "$1" in -m) echo arm64 ;; *) echo Darwin ;; esac'
stub sudo '[ "$1" = -n ] && { [ -n "$NO_SUDO" ] && exit 1; shift; }; exec "$@"'
stub brew 'case "$1" in --prefix) echo /nonexistent ;; esac; exit 0'
stub systemsetup '[ -n "$FAIL_SHARING" ] && exit 1; exit 0'
stub launchctl '[ -n "$FAIL_SHARING" ] && exit 1; [ "$1" = print ] && exit 113; exit 0'
stub zsh 'echo "$HOME/insecure"'
for s in defaults pmset nvram mdutil chflags chmod psql bun claude agent agy npx; do stub "$s" 'exit 0'; done
for s in bootstrap-asdf-tools install-agent-clis agent-team setup-check; do
  printf '#!/bin/sh\nexit 0\n' >"$tmp/dotfiles/script/$s.sh"
done

run_script() { # <PATH> <args...>
  local path=$1
  shift
  : >"$log"
  env -i HOME="$HOME" PATH="$path" DOTFILES="$tmp/dotfiles" FAIL_SHARING="${FAIL_SHARING:-}" NO_SUDO="${NO_SUDO:-}" \
    "$tools/bash" "$script" "$@" </dev/null 2>&1
}

pass=0
fail=0
check() { # <desc> <command>
  if eval "$2"; then
    pass=$((pass + 1))
    echo "ok   $1"
  else
    fail=$((fail + 1))
    echo "FAIL $1"
  fi
}

# 1. Dry run on a Mac with no Homebrew yet.
no_brew="$tmp/nobrew"
mkdir -p "$no_brew"
for s in uname launchctl systemsetup sudo; do ln -s "$stubs/$s" "$no_brew/$s"; done
run_script "$no_brew:$tools" --dry-run --skip-casks --skip-agent-config >"$tmp/dry.out"
dry_rc=$?
check "dry-run exits 0" "[ $dry_rc -eq 0 ]"
check "dry-run installs Homebrew with NONINTERACTIVE=1" "grep -q 'would run: NONINTERACTIVE=1 /bin/bash' '$tmp/dry.out'"
check "dry-run turns on Remote Login with -f" "grep -q 'sudo systemsetup -f -setremotelogin on' '$tmp/dry.out'"
check "dry-run starts Remote Login" "grep -q 'launchctl enable system/com.openssh.sshd' '$tmp/dry.out'"
check "dry-run starts Screen Sharing" "grep -q 'launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist' '$tmp/dry.out'"
check "dry-run starts File Sharing" "grep -q 'launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.smbd.plist' '$tmp/dry.out'"
check "dry-run answers npx without a prompt" "grep -q 'npx --yes playwright install' '$tmp/dry.out'"
check "dry-run runs nothing" "[ ! -s '$log' ] || ! grep -qv '^uname ' '$log'"

# 2. Real run with every command stubbed: Sharing succeeds.
run_script "$stubs:$tools" >"$tmp/ok.out"
ok_rc=$?
check "stubbed run exits 0" "[ $ok_rc -eq 0 ]"
check "stubbed run calls systemsetup -f" "grep -q '^systemsetup -f -setremotelogin on' '$log'"
check "stubbed run bootstraps Screen Sharing" "grep -q '^launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist' '$log'"
check "stubbed run bootstraps File Sharing" "grep -q '^launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.smbd.plist' '$log'"
check "stubbed run prints no fallback" "! grep -q 'System Settings > General > Sharing' '$tmp/ok.out'"

# 3. macOS refuses every Sharing command (TCC): the run goes on and names System Settings.
FAIL_SHARING=1 run_script "$stubs:$tools" >"$tmp/tcc.out"
tcc_rc=$?
check "refused Sharing does not abort" "[ $tcc_rc -eq 0 ] && grep -q 'completed successfully' '$tmp/tcc.out'"
for name in "Remote Login" "Screen Sharing" "File Sharing"; do
  check "refused $name prints the System Settings fallback" "grep -q 'System Settings > General > Sharing > $name' '$tmp/tcc.out'"
done
check "refused Sharing still runs agent config" "grep -q 'agent-team.sh machine' '$tmp/tcc.out'"

# 4. No sudo ticket (no terminal): Sharing is skipped with a sudo note, not a "macOS refused" one.
NO_SUDO=1 run_script "$stubs:$tools" >"$tmp/nosudo.out"
nosudo_rc=$?
check "no sudo does not abort" "[ $nosudo_rc -eq 0 ] && grep -q 'completed successfully' '$tmp/nosudo.out'"
check "no sudo prints the sudo note" "grep -q 'note: no sudo; Remote Login, Screen Sharing and File Sharing skipped' '$tmp/nosudo.out'"
check "no sudo does not blame macOS" "! grep -q 'macOS refused' '$tmp/nosudo.out'"
check "no sudo calls no sharing command" "! grep -q '^launchctl\\|setremotelogin' '$log'"

# 5. ~/dotfiles: linked to the checkout before agent-team.sh machine, refused when it is a real folder.
rm -rf "${HOME:?}/dotfiles"
run_script "$stubs:$tools" >/dev/null
check "run links ~/dotfiles to the checkout" "[ -L '$HOME/dotfiles' ] && [ \"\$(cd '$HOME/dotfiles' && pwd -P)\" = \"\$(cd '$tmp/dotfiles' && pwd -P)\" ]"
rm -f "$HOME/dotfiles"
run_script "$no_brew:$tools" --dry-run >"$tmp/dry-link.out"
check "dry-run shows the ~/dotfiles link" "grep -q 'would run: ln -sfn .*/dotfiles $HOME/dotfiles' '$tmp/dry-link.out'"
check "dry-run creates no link" "[ ! -e '$HOME/dotfiles' ]"
mkdir "$HOME/dotfiles"
run_script "$stubs:$tools" >"$tmp/realdir.out"
realdir_rc=$?
check "real ~/dotfiles folder stops the run" "[ $realdir_rc -ne 0 ] && grep -q 'dotfiles exists and is not a symlink' '$tmp/realdir.out'"
check "real ~/dotfiles folder stops before any install" "! grep -q '^brew ' '$log'"
rmdir "$HOME/dotfiles"

# 6. zsh compaudit covers Homebrew's completion folders, whose group write makes every new shell ask [y].
run_script "$stubs:$tools" >/dev/null
check "compaudit includes Homebrew zsh-completions" "grep -q '^zsh -fc .*share/zsh-completions' '$log'"
check "insecure completion folder loses group write" "grep -q '^chmod g-w $HOME/insecure' '$log'"

# 7. ~/.zprofile gets ~/.bun/bin once, so zsh -lc over ssh finds bun; a second run adds nothing.
rm -f "$HOME/.zprofile"
run_script "$stubs:$tools" >/dev/null
run_script "$stubs:$tools" >/dev/null
check "zprofile adds ~/.bun/bin" "grep -qx 'export PATH=\"\$HOME/.bun/bin:\$PATH\"' '$HOME/.zprofile'"
check "zprofile bun line is not repeated" "[ \"\$(grep -c '\.bun/bin' '$HOME/.zprofile')\" -eq 1 ]"
check "zprofile keeps the asdf shims line once" "[ \"\$(grep -c 'asdf}/shims' '$HOME/.zprofile')\" -eq 1 ]"
rm -f "$HOME/.zprofile"
run_script "$no_brew:$tools" --dry-run >/dev/null
check "dry-run writes no zprofile" "[ ! -e '$HOME/.zprofile' ]"

# 7b. ~/.zprofile is a symlink into the dotfiles repo (install.sh links it): the tracked file stays
# untouched and the PATH lines go to ~/.zshenv.local, which the tracked .zshenv sources.
printf '# tracked zprofile\n' >"$tmp/dotfiles/.zprofile"
cp "$tmp/dotfiles/.zprofile" "$tmp/zprofile.orig"
ln -sfn "$tmp/dotfiles/.zprofile" "$HOME/.zprofile"
rm -f "$HOME/.zshenv.local"
run_script "$stubs:$tools" >/dev/null
run_script "$stubs:$tools" >/dev/null
check "symlinked zprofile: tracked file untouched" "cmp -s '$tmp/dotfiles/.zprofile' '$tmp/zprofile.orig'"
check "symlinked zprofile: link kept" "[ -L '$HOME/.zprofile' ]"
check "symlinked zprofile: bun line goes to ~/.zshenv.local once" "[ \"\$(grep -c '\.bun/bin' '$HOME/.zshenv.local')\" -eq 1 ]"
check "symlinked zprofile: asdf shims line goes to ~/.zshenv.local once" "[ \"\$(grep -c 'asdf}/shims' '$HOME/.zshenv.local')\" -eq 1 ]"
rm -f "$HOME/.zprofile" "$HOME/.zshenv.local" "$tmp/dotfiles/.zprofile"

# 8. Root tune-ups use sudo -n, so a missing ticket skips them instead of prompting on /dev/tty.
run_script "$stubs:$tools" >/dev/null
check "tune-ups run through sudo -n" "grep -q '^sudo -n pmset -a sleep 0' '$log'"
check "no sudo call can prompt" "! grep '^sudo ' '$log' | grep -qv '^sudo -n '"
NO_SUDO=1 run_script "$stubs:$tools" >"$tmp/nosudo-tune.out"
check "no ticket: tune-ups skipped with a note" "grep -q 'note: root tuneup skipped: pmset -a sleep 0' '$tmp/nosudo-tune.out'"
check "no ticket: pmset never runs" "! grep -q '^pmset ' '$log'"
check "no ticket: no prompting sudo call" "! grep '^sudo ' '$log' | grep -qv '^sudo -n '"

# 9. lazygit and starship (#2681): the formula, the config links, and .zshrc/.zshenv when missing.
appsup="$HOME/Library/Application Support/lazygit"
rm -rf "$HOME/.config" "$HOME/Library" "$HOME/.zshrc" "$HOME/.zshenv"
run_script "$no_brew:$tools" --dry-run >"$tmp/dry-cfg.out"
check "dry-run installs lazygit" "grep -q 'would run: brew install lazygit' '$tmp/dry-cfg.out'"
check "dry-run links starship.toml" "grep -q 'would run: ln -sfn $tmp/dotfiles/.config/starship.toml $HOME/.config/starship.toml' '$tmp/dry-cfg.out'"
check "dry-run links the lazygit folder" "grep -q 'would run: ln -sfn $tmp/dotfiles/.config/lazygit $HOME/.config/lazygit' '$tmp/dry-cfg.out'"
check "dry-run links lazygit config.yml" "grep -q 'would run: ln -sfn $tmp/dotfiles/.config/lazygit/config.yml $appsup/config.yml' '$tmp/dry-cfg.out'"
check "dry-run links ~/.zshrc and ~/.zshenv" "grep -q 'ln -sfn $tmp/dotfiles/.zshrc $HOME/.zshrc' '$tmp/dry-cfg.out' && grep -q 'ln -sfn $tmp/dotfiles/.zshenv $HOME/.zshenv' '$tmp/dry-cfg.out'"
check "dry-run creates no config" "[ ! -e '$HOME/.config' ] && [ ! -e '$HOME/Library' ] && [ ! -L '$HOME/.zshrc' ]"
run_script "$stubs:$tools" >/dev/null
run_script "$stubs:$tools" >"$tmp/cfg2.out"
check "run links starship.toml" "[ \"\$(readlink '$HOME/.config/starship.toml')\" = '$tmp/dotfiles/.config/starship.toml' ]"
check "run links the lazygit folder" "[ \"\$(readlink '$HOME/.config/lazygit')\" = '$tmp/dotfiles/.config/lazygit' ]"
check "run links lazygit config.yml" "[ \"\$(readlink '$appsup/config.yml')\" = '$tmp/dotfiles/.config/lazygit/config.yml' ]"
check "run links ~/.zshrc and ~/.zshenv" "[ \"\$(readlink '$HOME/.zshrc')\" = '$tmp/dotfiles/.zshrc' ] && [ \"\$(readlink '$HOME/.zshenv')\" = '$tmp/dotfiles/.zshenv' ]"
check "second run nests no link in the lazygit folder" "[ ! -e '$tmp/dotfiles/.config/lazygit/lazygit' ] && [ ! -L '$tmp/dotfiles/.config/lazygit/lazygit' ]"
rm -f "$HOME/.zshrc" "$HOME/.config/starship.toml"
printf '# my zshrc\n' >"$HOME/.zshrc"
printf '# my starship\n' >"$HOME/.config/starship.toml"
run_script "$stubs:$tools" >"$tmp/own.out"
own_rc=$?
check "own ~/.zshrc is kept" "[ ! -L '$HOME/.zshrc' ] && grep -qx '# my zshrc' '$HOME/.zshrc'"
check "own starship.toml is kept" "[ ! -L '$HOME/.config/starship.toml' ] && grep -qx '# my starship' '$HOME/.config/starship.toml'"
check "own files print a note and the run goes on" "[ $own_rc -eq 0 ] && grep -q 'note: $HOME/.zshrc exists and is not a link; kept' '$tmp/own.out'"
rm -rf "$HOME/.config" "$HOME/Library" "$HOME/.zshrc" "$HOME/.zshenv"

# 10. mac/system_setup.sh keeps ~/.local/bin, writes PATH lines past a symlinked ~/.zprofile,
# and hands --server or DOTFILES_MAC_SERVER=1 to install_mac_server.sh. It has no dry run, so it
# runs in its own HOME on stubs; uname -m names no real arch, so no real brew shellenv is loaded.
ss_home="$tmp/ss-home"
ss_stubs="$tmp/ss-stubs"
mkdir -p "$ss_home/dotfiles/mac/bin" "$ss_home/dotfiles/script" "$ss_stubs"
for s in brew gh git chsh curl uname; do
  printf '#!/bin/sh\necho "%s $*" >>"%s"\n' "$s" "$log" >"$ss_stubs/$s"
done
printf 'echo testarch\n' >>"$ss_stubs/uname"
chmod +x "$ss_stubs"/*
printf '#!/bin/sh\necho mytool\n' >"$ss_home/dotfiles/mac/bin/mytool"
printf '#!/bin/sh\necho "install_mac_server $*" >>"%s"\n' "$log" >"$ss_home/dotfiles/mac/install_mac_server.sh"
printf '#!/bin/sh\nexit 0\n' >"$ss_home/dotfiles/mac/osxprep.sh"
for s in install_asdf install_node install_java_dev install_claude install_zed; do
  printf '#!/bin/sh\nexit 0\n' >"$ss_home/dotfiles/script/$s.sh"
done
for t in chmod mktemp cp ls; do [ -e "$tools/$t" ] || ln -s "$(type -P "$t")" "$tools/$t"; done
run_setup() { # <args...>
  : >"$log"
  env -i HOME="$ss_home" PATH="$ss_stubs:$tools" SHELL=/bin/zsh TMPDIR="$tmp" DOTFILES_MAC_SERVER="${DOTFILES_MAC_SERVER:-}" \
    "$tools/bash" "$root/mac/system_setup.sh" "$@" </dev/null 2>&1
}
mkdir -p "$ss_home/.local/bin"
printf 'agy\n' >"$ss_home/.local/bin/agy"
printf 'claude\n' >"$ss_home/.local/bin/claude"
run_setup >"$tmp/ss.out"
check "system_setup runs on the stubs" "grep -q '^brew update' '$log'"
check "system_setup keeps other CLIs in ~/.local/bin" "[ -f '$ss_home/.local/bin/agy' ] && [ -f '$ss_home/.local/bin/claude' ]"
check "system_setup links mac/bin scripts into ~/.local/bin" "[ \"\$(readlink '$ss_home/.local/bin/mytool')\" = '$ss_home/dotfiles/mac/bin/mytool' ]"
check "system_setup does not hand over without --server" "! grep -q '^install_mac_server' '$log'"
rm -rf "$ss_home/.local/bin"
ln -s "$ss_home/dotfiles/mac/bin" "$ss_home/.local/bin"
run_setup >/dev/null
check "system_setup replaces the old ~/.local/bin link with a folder" "[ -d '$ss_home/.local/bin' ] && [ ! -L '$ss_home/.local/bin' ] && [ -L '$ss_home/.local/bin/mytool' ]"
check "system_setup leaves mac/bin itself alone" "[ -f '$ss_home/dotfiles/mac/bin/mytool' ] && [ ! -L '$ss_home/dotfiles/mac/bin/mytool' ]"
printf '# tracked zprofile\n' >"$ss_home/dotfiles/.zprofile"
ln -sfn "$ss_home/dotfiles/.zprofile" "$ss_home/.zprofile"
run_setup >/dev/null
run_setup >/dev/null
check "system_setup: symlinked zprofile untouched" "[ \"\$(cat '$ss_home/dotfiles/.zprofile')\" = '# tracked zprofile' ]"
check "system_setup: asdf line goes to ~/.zshenv.local once" "[ \"\$(grep -c 'asdf}/shims' '$ss_home/.zshenv.local')\" -eq 1 ]"
run_setup --server --dry-run >/dev/null
check "system_setup --server hands over the other flags" "grep -qx 'install_mac_server --dry-run' '$log'"
check "system_setup --server runs no desktop step" "! grep -q '^brew ' '$log'"
DOTFILES_MAC_SERVER=1 run_setup >/dev/null
check "DOTFILES_MAC_SERVER=1 hands over to install_mac_server.sh" "grep -qx 'install_mac_server ' '$log' && ! grep -q '^brew ' '$log'"

# 11. install.sh --server or DOTFILES_MAC_SERVER=1 on macOS runs the server installer and skips desktop apps.
inst="$tmp/inst"
mkdir -p "$inst/script/lib" "$inst/mac" "$tmp/inst-home"
cp "$root/install.sh" "$inst/install.sh"
cp "$root/script/lib/dotfiles-source.sh" "$inst/script/lib/"
for s in mac/install_mac_server mac/system_setup script/setup-agent-skills script/install-agent-clis \
  script/setup-claude-code script/setup-claude-desktop script/setup-cursor script/setup-orca script/setup-obsidian \
  script/setup-vscode script/setup-antigravity script/setup-zed script/setup-grok; do
  printf '#!/bin/sh\necho "%s" >>"%s"\n' "$s" "$log" >"$inst/$s.sh"
done
run_install() { # <args...>
  : >"$log"
  env -i HOME="$tmp/inst-home" PATH="$ss_stubs:$tools" OSTYPE=darwin22 DOTFILES_SKIP_SETUP_CHECK=1 \
    DOTFILES_MAC_SERVER="${DOTFILES_MAC_SERVER:-}" "$tools/bash" "$inst/install.sh" "$@" </dev/null >/dev/null 2>&1
}
desktop_apps='^script/setup-\(claude-desktop\|obsidian\|vscode\|zed\)$'
kept='script/setup-agent-skills script/install-agent-clis script/setup-claude-code script/setup-cursor script/setup-orca script/setup-antigravity script/setup-grok'
run_install
check "install.sh on a desktop Mac runs system_setup.sh" "grep -qx mac/system_setup '$log' && ! grep -q install_mac_server '$log'"
check "install.sh on a desktop Mac runs the desktop app setups" "[ \"\$(grep -c '$desktop_apps' '$log')\" -eq 4 ]"
for mode in "--server" "env"; do
  if [ "$mode" = env ]; then DOTFILES_MAC_SERVER=1 run_install; else run_install --server; fi
  check "install.sh $mode runs install_mac_server.sh" "grep -qx mac/install_mac_server '$log' && ! grep -q mac/system_setup '$log'"
  check "install.sh $mode skips the desktop app setups" "! grep -q '$desktop_apps' '$log'"
  for k in $kept; do
    check "install.sh $mode still runs $k" "grep -qx '$k' '$log'"
  done
done
run_install --bogus
check "install.sh refuses an unknown option" "[ ! -s '$log' ]"

# 12. Lint.
check "shellcheck passes" "shellcheck -x '$script' '$0'"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
