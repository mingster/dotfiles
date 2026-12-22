- Fix `wrap-up.sh` running out of time while listing Orca dispatches, which stopped all local worktree cleanup. It now
  reads only workers that are not released, asks each paired host once, and a slow paired host no longer blocks this
  host's cleanup (#2836).
- Run `wrap-up.sh --daily` twice a day on a Linux host with a headless Orca (#2836).
