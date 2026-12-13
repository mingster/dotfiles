#!/usr/bin/env bash
# start-remote-worker.sh hands --effort through to Orca's worker start unchanged (#2509).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/orca" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/orca.log"
case "\$1 \$2" in
  "worktree list") printf '%s\n' '{"result":{"worktrees":[{"path":"/srv/main","isMainWorktree":true}]}}' ;;
  "terminal create") printf '%s\n' '{"result":{"terminal":{"handle":"term_fixture"}}}' ;;
  "terminal wait") printf '%s\n' '{"result":{"wait":{"satisfied":true,"status":"exited","exitCode":0}}}' ;;
  "terminal close"|"orchestration worker-start") printf '%s\n' '{"result":{}}' ;;
  *) exit 99 ;;
esac
EOS
chmod +x "$tmp/orca"
printf 'import sys\nsys.exit(0)\n' >"$tmp/gate.py"

ORCA_CLI_COMMAND="$tmp/orca" USAGE_GATE_CLI="$tmp/gate.py" \
  bash "$here/../start-remote-worker.sh" --on fixture-environment --agent claude --model opus --effort high \
  --worktree path:/srv/fixture --spec 'Fixture task' >"$tmp/out" 2>"$tmp/err"
ec=$?

if [ "$ec" = 0 ] && grep -q '^orchestration worker-start .*--agent claude --model opus --effort high ' "$tmp/orca.log"; then
  echo "start-remote-worker: 1 passed, 0 failed"
else
  echo "FAIL: --effort did not reach the worker start (ec=$ec) $(cat "$tmp/err" "$tmp/orca.log")"
  exit 1
fi
