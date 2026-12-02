#!/bin/bash

#no longer needed in high sierra
#sudo chown -R $(whoami):admin /usr/local

# shellcheck source=../../script/lib/app-path.sh disable=SC1091
. "$HOME/dotfiles/script/lib/app-path.sh"

brew update

# Leave out the toolchain: the orca, antigravity and antigravity-ide casks and the bun formula.
# A tap cask can print as stablyai/orca/orca, so compare the last path part.
skip_toolchain() { awk -F/ '$NF != "orca" && $NF != "antigravity" && $NF != "antigravity-ide" && $NF != "bun"'; }
# A failed listing is reported and skipped; the rest of the script still runs.
formulae=$(brew outdated --formula --quiet) || { echo "update.sh: brew outdated --formula failed; no formulae upgraded" >&2; formulae=; }
formulae=$(printf '%s\n' "$formulae" | skip_toolchain)
# shellcheck disable=SC2086
[ -z "$formulae" ] || brew upgrade --formula $formulae
casks=$(brew outdated --cask --greedy --quiet) || { echo "update.sh: brew outdated --cask failed; no casks upgraded" >&2; casks=; }
casks=$(printf '%s\n' "$casks" | skip_toolchain)
# shellcheck disable=SC2086
[ -z "$casks" ] || brew upgrade --cask --greedy $casks

# A cask whose app sits in another folder than brew recorded (an old HOMEBREW_CASK_OPTS
# appdir, or an app moved by hand) fails to upgrade with "App source is
# not there". Reinstall each one over the app where it really is.
# Only a cask still outdated after the upgrade needs it, so list again.
still=$(brew outdated --cask --greedy --quiet | skip_toolchain)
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

# The agent toolchain (Orca, agy, bun) belongs to script/fleet-toolchain-check.sh, so this
# script leaves it alone. Upgrade Orca with `fleet-toolchain-check.sh --apply`, agy with `--update-agy`.
echo "Skipped Orca, antigravity and bun. Use fleet-toolchain-check.sh --apply (Orca) and --update-agy (agy)."
