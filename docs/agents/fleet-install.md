# Fleet software installs

Read this before changing how a host installs or cleans node, bun, npm or Playwright.

## Weekly cache cleanup

`script/weekly-cache-clean.sh`, called by `wrap-up.sh --daily` (#2215 decision 5A). It acts when its stamp
(`weekly-cache-clean.stamp` in the agent-team state folder) is 7 or more days old, so a missed day runs next time.
The daily round log gets one line: ran (with the space freed), not due, partial (with what was skipped) or failed.
The full listing is in the daily detail log.

| Part | Removes | Skipped while |
|------|---------|---------------|
| npm | `npm cache clean --force`, then `~/.npm/_npx` (entries in use stay) | an npm install runs, or an npm or npx process younger than 10 minutes |
| Playwright | browser revision folders no main checkout needs | a Playwright command, test worker or cached browser runs |

An older `npm exec` or `npx` process is a server (an MCP server, for example) and does not block. An `_npx` entry
stays when a process runs from it, or a running `npm exec` or `npx` asked for one of its packages.

Playwright keeps the revisions listed by the Playwright installed in each main checkout from `orca repo list`.
A checkout that depends on Playwright but has not installed it is ignored and named in the detail log. Nothing is
removed when the list cannot be read or no main checkout has it installed. `ffmpeg`, MCP browser profiles and links
are never touched. An ignored checkout, a worktree on a newer Playwright, or a tool outside the main checkouts gets
its browser back with `playwright install`.

The stamp updates only when both parts ran, so a skipped part is retried the next day.

The bun cache is not part of this step. The daily round already handles it.

Preview (the default), which removes nothing and ignores the stamp: `bash script/weekly-cache-clean.sh`.
Only `--apply` removes.

Delete guard: a removal is allowed only for `_npx` or something inside it, or for a stale browser folder the scan chose.
A path with a `..` segment or a link on the way down is refused, and a cache folder that is itself a link is reported and
skipped, not cleaned.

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
