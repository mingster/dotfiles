#!/bin/bash

# yay runs pacman -Syu first, then upgrades AUR packages. Orca (stably-orca-bin) is left to
# script/fleet-toolchain-check.sh, which follows the coordinator's version and upgrades only with no
# live agent. Pass --noconfirm to run it unattended.
yay -Syu --ignore stably-orca-bin "$@"

echo "Skipped Orca. Use fleet-toolchain-check.sh --apply (Orca) and --update-agy (agy)."
