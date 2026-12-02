#!/bin/bash

#no longer needed in high sierra
#sudo chown -R $(whoami):admin /usr/local

# shellcheck source=../../script/lib/app-path.sh disable=SC1091
. "$HOME/dotfiles/script/lib/app-path.sh"

# Orca, agy (the antigravity casks) and bun belong to script/fleet-toolchain-check.sh: peers follow
# the coordinator's versions, Orca upgrades only with no live agent, and a cask upgrade loses the agy
# sign-in. Drop them from a brew list. The last path part is compared because a tap cask prints as
# stablyai/orca/orca.
skip_toolchain() {
  awk -F/ '$NF != "orca" && $NF != "antigravity" && $NF != "antigravity-ide" && $NF != "bun"'
}

brew update

formulae=$(brew outdated --formula --quiet) || {
  echo "update.sh: brew outdated --formula failed; no formulae upgraded" >&2
  formulae=
}
formulae=$(printf '%s\n' "$formulae" | skip_toolchain)
# shellcheck disable=SC2086 # one word per formula
[ -z "$formulae" ] || brew upgrade --formula $formulae

casks=$(brew outdated --cask --greedy --quiet) || {
  echo "update.sh: brew outdated --cask failed; no casks upgraded" >&2
  casks=
}
casks=$(printf '%s\n' "$casks" | skip_toolchain)
# shellcheck disable=SC2086 # one word per cask
[ -z "$casks" ] || brew upgrade --cask --greedy $casks

# A cask whose app sits in another folder than brew recorded (an old HOMEBREW_CASK_OPTS
# appdir, or an app moved by hand) fails to upgrade with "App source is
# not there". List again after the upgrade and reinstall each one still outdated over the app
# where it really is.
still=$(brew outdated --cask --greedy --quiet) || {
  echo "update.sh: brew outdated --cask failed after the upgrade; no casks reinstalled" >&2
  still=
}
still=$(printf '%s\n' "$still" | skip_toolchain)
for cask in $still; do
  app=$(brew info --cask --json=v2 "$cask" | jq -r '[.casks[0].artifacts[] | select(.app) | .app[0] | strings][0] // empty')
  [ -n "$app" ] || continue
  for dir in $APP_DIRS /Applications/Utilities; do
    if [ -d "$dir/$app" ]; then
      brew install --cask --force --appdir="$dir" "$cask"
      break
    fi
  done
done

mas upgrade

brew cleanup
brew doctor

rm -rf ~/Library/Caches/Homebrew/downloads/*
softwareupdate --all --install --force

echo "Skipped Orca, antigravity and bun. Use fleet-toolchain-check.sh --apply (Orca) and --update-agy (agy)."
