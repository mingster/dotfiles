* `wrap-up.sh` removes a dead worktree that holds read only module folders at the first try. Before, each one gave thousands of `Permission denied` lines and used up the round. Kept worktrees are never changed (#2898).
* The daily wrap-up gives each repo time by its number of worktrees and starts the weekly cache cleanup after the repos. Merged `~/orca-rh` worktrees go after 24 hours, and `lead-train` always stays (#2898).
* `install-fleet-automations.sh` sets `WRAP_UP_ISSUE_REPO` in the Linux wrap-up service, so failed rounds there open an issue. Run `--install` again on each Linux host (#2898).
* `team-audit.sh --check` and the daily self-regression brief report a failed, stale or `LOW_DISK` wrap-up on any fleet host as P1 (#2898).
