fix(arch): gate yay behind DOTFILES_FULL; fix cp lazygit typo

- Move yay (and base-devel) install inside `DOTFILES_FULL=1` block so slim Arch setup never clones or builds an AUR helper.
- Fix typo `sudo cplazygit` to `sudo cp lazygit` in the lazygit install block.
- Add focused tests in slim-install.test.sh verifying both fixes.
