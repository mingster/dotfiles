`script/check-pr-body.sh` loads its inline Python acceptance checker with `IFS= read -r -d ''` instead of `$(cat <<'PY' ...)` so macOS `/bin/bash` 3.2 runs without a heredoc syntax error (#2353).
