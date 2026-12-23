`test_worker_placement.py` no longer reads the host's own `_checks.lock` and heavy-gate slots, so it passes inside a `head-checks.sh` run (#2885).
