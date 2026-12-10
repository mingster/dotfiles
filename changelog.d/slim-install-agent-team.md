# Slim default install to agent team only

`bash install.sh` now installs only the agent team by default: Homebrew, git, gh, asdf, Node, Bun, jq, shellcheck, orca (macOS only), claude, agy, grok, copilot, and their shared config.

Workstation extras (fonts, kitty, tmux, lf, fzf, lazygit, starship, mas, Java, Zed, VS Code, Obsidian, Claude Desktop, Cursor GUI) are gated behind `DOTFILES_FULL=1`.

The orca CLI install moves into `setup-orca.sh` so it runs in the default path; it is macOS-only via Homebrew cask (Linux skips it). Cursor config wiring (rules, hooks, settings) also runs by default; only the app install is gated.

A shared `script/lib/orca-bin.sh` helper centralises Orca binary resolution across `setup-agent-skills.sh`, `check-skill-collisions.sh`, and `setup-check.sh`, checking PATH, `~/.orca/cli/bin`, `/Applications/Orca.app`, and `~/Applications/Orca.app` in that order. `setup-check.sh` now uses `find_orca_bin` on macOS instead of a bare `command -v orca`, so it correctly finds Orca when it is installed as an app bundle but not yet on PATH.
