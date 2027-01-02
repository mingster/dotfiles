* `tune-worker-budgets.py` now rejects `--input -` when stdin is a terminal instead of hanging on `sys.stdin.read()`, clearing the `check-stdin-scripts.py` and `team-audit.test.sh` failures (#3593).
