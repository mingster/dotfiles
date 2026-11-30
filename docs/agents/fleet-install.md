# Fleet software installs

Read this before changing how a host installs or cleans node, bun, npm or Playwright.

## Weekly cache cleanup

`script/weekly-cache-clean.sh`, called by `wrap-up.sh --daily` (#2215 decision 5A). It acts when its stamp
(`weekly-cache-clean.stamp` in the agent-team state folder) is 7 or more days old, so a missed day runs next time.
The daily round log gets one line: ran (with the space freed), not due, partial (with what was skipped) or failed.
The full listing is in the daily detail log.

| Part | Removes | Skipped while |
|------|---------|---------------|
| npm | `npm cache clean --force`, then `~/.npm/_npx` | an npm or npx process runs, or any process runs from `_npx` |
| Playwright | browser revision folders no main checkout needs | a Playwright command, test worker or cached browser runs |

Playwright keeps the revisions listed by the Playwright installed in each main checkout from `orca repo list`.
Nothing is removed when that cannot be known: the list cannot be read, a project depends on Playwright but has not
installed it, or no project has it. `ffmpeg`, MCP browser profiles and links are never touched. A worktree on a newer
Playwright, or a tool outside the main checkouts, gets its browser back with `playwright install`.

The stamp updates only when both parts ran, so a skipped part is retried the next day.

The bun cache is not part of this step. The daily round already handles it.

Preview (the default), which removes nothing and ignores the stamp: `bash script/weekly-cache-clean.sh`.
Only `--apply` removes.
