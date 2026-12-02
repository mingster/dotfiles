#!/bin/bash

# yay runs pacman -Syu first, then upgrades AUR packages. Pass --noconfirm to run it unattended.
# Orca (stably-orca-bin) belongs to script/fleet-toolchain-check.sh, so it is left out here.
yay -Syu --ignore stably-orca-bin "$@"

echo "Skipped Orca. Use fleet-toolchain-check.sh --apply to upgrade it."
