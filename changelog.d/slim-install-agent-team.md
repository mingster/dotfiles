# Slim default install to agent team only

`bash install.sh` now installs only the agent team by default: Homebrew, git, gh, asdf, Node, Bun, jq, shellcheck, orca, claude, agy, grok, copilot, and their shared config.

Workstation extras (fonts, kitty, tmux, lf, fzf, lazygit, starship, mas, Java, Zed, VS Code, Obsidian, Claude Desktop, Cursor GUI) are gated behind `DOTFILES_FULL=1`.

The orca CLI install moves from `install_my_software.sh` into `setup-orca.sh` so it runs in the default path. Cursor config wiring (rules, hooks, settings) also runs by default; only the app install is gated.
