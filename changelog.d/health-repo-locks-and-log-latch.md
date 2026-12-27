# Health repo hygiene, log latch, and periodic plist detection (#3084)

* Added Medium-tier `repo_hygiene` check in `script/fleet-health-check.sh` reporting dirty, detached, behind `origin/main`, or unreadable checkouts, a single `git missing` notice when `git` is absent, and stale `.git/index.lock` or state lock files (older than 30 minutes) as `P2` without running destructive git commands.
* Updated `claude_auth` in `script/fleet-health-check.sh` to flag `unread` secondary managed Claude accounts as `P2` and record `unread_accounts` in JSON facts.
* Fixed the log-tail latch in `script/support-bot-health.sh` with bounded 256 KiB reads, newline-snapped per-log byte offsets, `dev`/`ino`/anchor checks for rotation and truncate-in-place-and-regrow, per-pattern handled offsets preserving co-occurring P1 errors, unconditional live-terminal resolution for `no_sender_terminal`, and uniform post-error healthy-line recovery across all fatal patterns.
* Added automatic `StartInterval` and `StartCalendarInterval` LaunchAgent plist detection in `script/support-bot-health.sh`, defaulting `require_running` to `false` for periodic jobs unless overridden in config.
