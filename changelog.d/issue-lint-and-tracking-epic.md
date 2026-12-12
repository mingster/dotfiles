### Changed

- Briefs and issue bodies are rejected for catch all Allowed files folders, script or auth work with no failure path check, and `size:L` issues marked ready. A builder no longer starts on a `size:L` issue without `--allow-large`. Tracking epics with no active slice are now flagged (#2434).
