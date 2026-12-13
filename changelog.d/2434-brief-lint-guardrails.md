### Changed

- `brief-lint.sh` rejects a build brief whose Allowed files names a whole catch all folder (`changelog.d/`, `web/src/actions/`, `web/src/lib/`, `script/`), and a script, bin, `check-*`, auth, security, parser or guard path with no failure path Acceptance item. It warns past 8 non-test files. `--issue-body --labels` fails a `size:L` issue marked `ready-for-agent`, and fleet-watch passes those labels and relints when they change (#2490, #2434).
