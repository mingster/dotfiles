#!/usr/bin/env bash
# start-remote-worker.sh hands --effort through to Orca's worker start unchanged (#2509) and enforces the
# "#<issue>|<role>" title of worker-startup.sh before any gate or Orca call (#2845).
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
cat >"$tmp/gate.py" <<EOS
import sys
with open("$tmp/gate.log", "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\\n")
sys.exit(0)
EOS

pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }
start() { # [title flags...]: runs the script with fresh logs and sets ec
  : >"$tmp/orca.log"
  : >"$tmp/gate.log"
  ec=0
  ORCA_CLI_COMMAND="$tmp/orca" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/../start-remote-worker.sh" --on fixture-environment --agent claude --model opus --effort high \
    --worktree path:/srv/fixture --spec 'Fixture task' "$@" >"$tmp/out" 2>"$tmp/err" || ec=$?
}
accepts() { # <title> [flag]
  start "${2:---task-title}" "$1"
  if [ "$ec" = 0 ] && grep -Fq -- "--task-title $1" "$tmp/orca.log" && ! grep -Fq -- ' --title ' "$tmp/orca.log"; then
    ok
  else
    bad "${2:---task-title} '$1' should start and reach Orca as --task-title (ec=$ec) $(cat "$tmp/err" "$tmp/orca.log")"
  fi
}
refuses() { # <text the reason names> [title flags...]
  local want=$1
  shift
  start "$@"
  if [ "$ec" = 2 ] && grep -Fq -- "$want" "$tmp/err" && grep -Fq "'#<issue>|<role>'" "$tmp/err" \
    && grep -Fq 'script/worker-startup.sh' "$tmp/err" && [ ! -s "$tmp/orca.log" ] && [ ! -s "$tmp/gate.log" ]; then
    ok
  else
    bad "title args '$*' should exit 2 before the gate and Orca, naming '$want' (ec=$ec) $(cat "$tmp/err" "$tmp/orca.log" "$tmp/gate.log")"
  fi
}

accepts '#123|fullstack-dev'
grep -q '^orchestration worker-start .*--agent claude --model opus --effort high ' "$tmp/orca.log" && ok \
  || bad "--effort did not reach worker start ($(cat "$tmp/orca.log"))"
grep -Fq -- 'check --provider claude --model opus --host fixture-environment' "$tmp/gate.log" && ok \
  || bad "--host did not reach the usage gate ($(cat "$tmp/gate.log"))"
accepts '#123|qa-sdet|r2-review'
accepts '#123|qa-sdet|r2-review' --title
for role in ux-uat fullstack-dev-small fullstack-dev-strong; do accepts "#123|$role"; done

refuses 'no title given'
refuses 'no title given' --task-title ''
refuses "malformed title 'Fix bug'" --task-title 'Fix bug'
refuses "malformed title 'Fix bug'" --title 'Fix bug'
refuses 'malformed title' --task-title '123|fullstack-dev'
refuses 'malformed title' --task-title '#123|qa-sdet|'
refuses "unknown role 'unknown-role'" --task-title '#123|unknown-role'

refuses "malformed title 'Fix bug'" --task task_1 --retry-of ctx_1 --task-title 'Fix bug'
refuses 'no title given' --task task_1
start --task task_1 --retry-of ctx_1
[ "$ec" = 0 ] && grep -q '^orchestration worker-start .*--task task_1 --retry-of ctx_1' "$tmp/orca.log" && ok \
  || bad "a retry of an existing task needs no title (ec=$ec) $(cat "$tmp/err")"

start --title '#123|qa-sdet' --task-title 'Fix bug'
[ "$ec" = 2 ] && grep -q 'title given twice' "$tmp/err" && ok || bad "two titles should exit 2 (ec=$ec) $(cat "$tmp/err")"

# One form rule: both scripts must hold the same regex.
form() { grep -oE '=~ \^#\[0-9\][^ ]+' "$here/../$1" | head -n 1; }
[ -n "$(form worker-startup.sh)" ] && [ "$(form worker-startup.sh)" = "$(form start-remote-worker.sh)" ] && ok \
  || bad "title regex differs: '$(form worker-startup.sh)' and '$(form start-remote-worker.sh)'"

echo "start-remote-worker: $pass passed, $fail failed"
[ "$fail" = 0 ]
