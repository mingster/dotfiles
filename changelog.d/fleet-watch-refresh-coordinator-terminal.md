### Fixed

- fleet-watch: when a worker start fails with `consumer_fenced`, it reads the run's coordinator terminal from `run-show` once and retries the start with the new handle. After an Orca restart, issue and PR starts no longer turn into manual coordinator handoffs. When `run-show` fails, names the same handle, or the retry is still fenced, the start falls back to the handoff notice (#2817).
