# Fleet install rules

## Node versions

The daily wrap-up (`script/wrap-up.sh --daily`) calls `script/prune-node-versions.sh`, which removes asdf node versions that no project needs (#2215 decision 2A).

The keep set is the union of:

- every pinned `nodejs` version in `.tool-versions` of each repo wrap-up visits, each live worktree of those repos, and `~/.tool-versions`;
- the highest installed version below each pin (the previous pin);
- any version a running process uses (found by its path under `installs/nodejs/<version>/`).

Every other installed version is removed with `asdf uninstall nodejs <version>`. The daily round log lists each version as `node: keep ...`, `node: uninstalled ...` or `node: [dry-run] would uninstall ...`. A removed version comes back with `asdf install nodejs <version>`.

Safe by design:

- No asdf on PATH, or no pin found in any project: the step prints `skipped` and wrap-up does not fail.
- Only asdf versions are touched. A system or brew node is never removed.
- `--dry-run` lists what would go. `--keep-set` prints the kept versions, for the toolchain report.
