#!/usr/bin/env bash
# Exercise the launch boundary without starting an agent or writing to the real HOME.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=tests/lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
# Resolve python before HOME changes; the asdf shim otherwise loses its installs.
path_no_asdf=$(printf '%s\n' "${PATH//:/$'\n'}" | grep -v '/\.asdf/shims$' | paste -sd: -)
python_bin=$(PATH="$path_no_asdf" type -P python3)
[ -x "$python_bin" ] || { echo "missing python3" >&2; exit 1; }
mkdir -p "$tmp/home" "$tmp/bin"
export HOME="$tmp/home" DOTFILES="$root" CURSOR_TEST_LOG="$tmp/calls" ORCA_CLI_COMMAND="$tmp/bin/orca"
PATH="$tmp/bin:$(dirname "$python_bin"):/usr/bin:/bin"
export PATH
export USAGE_GATE_CLI="$tmp/gate.py"
printf 'import sys\nsys.exit(0)\n' > "$USAGE_GATE_CLI"
cat > "$ORCA_CLI_COMMAND" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$CURSOR_TEST_LOG"
case "$*" in
  'worktree create '*)
    if [ -n "${CURSOR_FAIL_CREATE:-}" ]; then
      echo '{"ok":false,"error":"fixture create failed"}'
      echo 'fixture create stderr' >&2
      exit 17
    fi
    printf '%s\n' '{"result":{"worktree":{"path":"/tmp/example.repo/work tree.v1"}}}' ;;
  'worktree set '*) printf '%s\n' '{"ok":true,"result":{}}' ;;
  'orchestration worker-start '*)
    python3 - <<'PY'
import json, os
from datetime import datetime
with open(os.environ['HOME'] + '/.cursor/projects/tmp-example-repo-work tree-v1/.workspace-trusted') as f:
    marker = json.load(f)
assert marker['workspacePath'] == '/tmp/example.repo/work tree.v1'
datetime.strptime(marker['trustedAt'], '%Y-%m-%dT%H:%M:%SZ')
PY
    printf '%s\n' '{"result":{"state":"dispatched"}}' ;;
  *) exit 99 ;;
esac
STUB
chmod +x "$ORCA_CLI_COMMAND"
printf 'Do the fixture task.\n' > "$tmp/spec"
launch() { bash "$root/script/start-cursor-worker.sh" --run run_fixture --spec "$tmp/spec" --title 'fullstack-dev - fixture' --model composer-2.5 --from term_fixture "$@"; }
for strong in elon architect-pm secops-finops; do
  : > "$CURSOR_TEST_LOG"
  if launch --title "$strong - fixture job" --worktree-path '/tmp/example.repo/work tree.v1' >"$tmp/result" 2>&1; then
    echo "FAIL: Strong role $strong was accepted" >&2; exit 1
  fi
  grep -Fq 'start-cursor-worker: Strong tier role' "$tmp/result" \
    || { echo "FAIL: missing Strong tier refusal for $strong" >&2; exit 1; }
  test ! -s "$CURSOR_TEST_LOG" || { echo "FAIL: Strong role $strong reached Orca" >&2; exit 1; }
  echo "PASS: Strong role $strong is refused before Orca"
done
: > "$CURSOR_TEST_LOG"
printf 'read /tmp/.claude/agents/architect-pm.md first\n' > "$tmp/spec"
if launch --title 'fullstack-dev - fixture' --worktree-path '/tmp/example.repo/work tree.v1' >"$tmp/result" 2>&1; then
  echo 'FAIL: Strong role in spec was accepted' >&2; exit 1
fi
grep -Fq 'start-cursor-worker: Strong tier role' "$tmp/result"
test ! -s "$CURSOR_TEST_LOG"
echo 'PASS: Strong role named in the spec is refused before Orca'
: > "$CURSOR_TEST_LOG"
printf 'read /tmp/.claude/agents/qa-sdet.md first\n' > "$tmp/spec"
launch --title 'qa-sdet - fixture job' --model grok-4.7-high --worktree-path '/tmp/example.repo/work tree.v1' > "$tmp/result"
grep -q 'orchestration worker-start' "$CURSOR_TEST_LOG" \
  || { echo "FAIL: qa-sdet on Cursor grok did not reach Orca" >&2; cat "$tmp/result"; exit 1; }
grep -q -- '--model grok-4.7-high' "$CURSOR_TEST_LOG"
echo 'PASS: qa-sdet on Cursor grok is accepted'
# --- #1328: the brief sent to Orca starts with "Worker role: <role>", same helper as worker-startup.sh ---
printf 'Do the fixture task.\n' > "$tmp/spec"
stamp_check() { # <label> <expected role> <launch args...>
  local label=$1 want=$2 first
  shift 2
  : > "$CURSOR_TEST_LOG"
  launch "$@" --worktree-path '/tmp/example.repo/work tree.v1' > "$tmp/result"
  first=$(grep 'orchestration worker-start' "$CURSOR_TEST_LOG" | head -1 | sed 's/.*--spec //')
  [ "$first" = "Worker role: $want" ] \
    || { echo "FAIL: stamp $label: first line '$first', want 'Worker role: $want'" >&2; exit 1; }
  [ "$(grep -c 'Worker role:' "$CURSOR_TEST_LOG")" = 1 ] \
    || { echo "FAIL: stamp $label: not exactly one stamp" >&2; exit 1; }
  echo "PASS: stamp $label"
}
for r in fullstack-dev fullstack-dev-small fullstack-dev-debug qa-sdet; do
  stamp_check "title #7|$r" "$r" --title "#7|$r"
done
stamp_check '--role only' fullstack-dev-small --title 'free text title' --role fullstack-dev-small
stamp_check 'title wins over --role' fullstack-dev --title '#7|fullstack-dev' --role qa-sdet
# Byte for byte what worker-startup.sh writes: both call stamp_worker_role from lib/worker-role.sh.
grep -q 'lib/worker-role.sh' "$root/script/worker-startup.sh" "$root/script/start-cursor-worker.sh"
echo 'PASS: both starters source the one stamp helper'
printf 'Do the fixture task.\n' > "$tmp/spec"
launch --name fixture --repo /tmp/example.repo --base-branch origin/main > "$tmp/result"
grep -q 'worktree create.*--base-branch origin/main' "$CURSOR_TEST_LOG"
grep -q 'orchestration worker-start' "$CURSOR_TEST_LOG"
grep -q -- '--agent cursor' "$CURSOR_TEST_LOG"
grep -q -- '--model composer-2.5' "$CURSOR_TEST_LOG"
grep -Fq 'Do the fixture task.' "$CURSOR_TEST_LOG"
grep -q -- '--worktree path:/tmp/example.repo/work tree.v1' "$CURSOR_TEST_LOG"
echo 'PASS: new worktree is trusted at the encoded path before dispatch'
grep -Fxq -- 'worktree set --worktree path:/tmp/example.repo/work tree.v1 --workspace-status in-progress' "$CURSOR_TEST_LOG"
echo 'PASS: new worktree is set in-progress on the board'
for selector in id:abc path:/tmp/example.repo; do
  : > "$CURSOR_TEST_LOG"
  launch --name fixture --repo "$selector" --base-branch origin/main > "$tmp/result"
  grep -Fq -- "--repo $selector --base-branch" "$CURSOR_TEST_LOG"
  echo "PASS: local repo selector $selector is passed through unchanged"
done
: > "$CURSOR_TEST_LOG"
launch --name fixture --repo id:abc > "$tmp/result"
grep -Fq -- '--repo id:abc --setup' "$CURSOR_TEST_LOG"
echo 'PASS: local id selector uses the Orca default base without local git access'
cat > "$tmp/bin/git" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
test "$#" -eq 6
test "$1" = -C && test "$2" = '/tmp/example repo'
test "$3 $4 $5 $6" = 'symbolic-ref --quiet --short refs/remotes/origin/HEAD'
echo origin/fixture-main
STUB
chmod +x "$tmp/bin/git"
export PATH="$tmp/bin:$PATH"
for selector in '/tmp/example repo' 'path:/tmp/example repo'; do
  : > "$CURSOR_TEST_LOG"
  launch --name fixture --repo "$selector" > "$tmp/result"
  grep -Fq -- '--repo path:/tmp/example repo --base-branch origin/fixture-main' "$CURSOR_TEST_LOG"
  echo 'PASS: local path resolves its default base using the unprefixed directory'
done
: > "$CURSOR_TEST_LOG"
launch --worktree-path '/tmp/example.repo/work tree.v1' > "$tmp/result"
! grep -q 'worktree create' "$CURSOR_TEST_LOG"
echo 'PASS: existing worktree can be trusted and dispatched again'
: > "$CURSOR_TEST_LOG"
if CURSOR_FAIL_CREATE=1 launch --name fixture --repo /tmp/example.repo --base-branch origin/main > "$tmp/result" 2>&1; then
  echo 'FAIL: failed local creation was accepted' >&2; exit 1
else
  test "$?" -eq 17
fi
grep -q 'fixture create failed' "$tmp/result"
grep -q 'fixture create stderr' "$tmp/result"
if grep -q 'worker-start' "$CURSOR_TEST_LOG"; then
  echo 'FAIL: failed local worktree creation dispatched a worker' >&2; exit 1
fi
echo 'PASS: failed local worktree creation prints diagnostics and preserves exit status before dispatch'
# The remote command must write into the execution host HOME before dispatch.
export CURSOR_REMOTE_HOME="$tmp/remote-home"
mkdir -p "$CURSOR_REMOTE_HOME"
mkdir -p "$CURSOR_REMOTE_HOME/bin"
printf '#!/bin/sh\nexit 0\n' > "$CURSOR_REMOTE_HOME/bin/agent"
chmod +x "$CURSOR_REMOTE_HOME/bin/agent"
cat > "$ORCA_CLI_COMMAND" <<'STUB'
#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
with open(os.environ['CURSOR_TEST_LOG'], 'a') as f:
    f.write(json.dumps(args) + '\n')
def value(flag):
    return args[args.index(flag) + 1]
def reply(result):
    print(json.dumps({'ok': True, 'result': result}))
if args[:2] == ['worktree', 'create']:
    assert value('--environment') == 'fixture-environment'
    assert value('--repo') == os.environ.get('CURSOR_EXPECT_REPO', 'path:/srv/example.repo')
    if os.environ.get('CURSOR_FAIL_CREATE'):
        print('{"ok":false,"error":"fixture create failed"}')
        print('fixture create stderr', file=sys.stderr)
        sys.exit(17)
    reply({'worktree': {'path': '/srv/example.repo/work tree.v1'}})
elif args[:2] == ['worktree', 'set']:
    assert value('--environment') == 'fixture-environment'
    assert value('--worktree') == 'path:/srv/example.repo/work tree.v1'
    assert value('--workspace-status') == 'in-progress'
    reply({})
elif args[:2] == ['terminal', 'create']:
    assert value('--environment') == 'fixture-environment'
    assert value('--worktree') == 'path:/srv/example.repo/work tree.v1'
    env = dict(os.environ, HOME=os.environ['CURSOR_REMOTE_HOME'])
    if value('--command').startswith('if command -v'):
        env['PATH'] = str(Path(os.environ['CURSOR_REMOTE_HOME'], 'bin'))
        code = subprocess.run(value('--command'), shell=True, env=env).returncode
    elif os.environ.get('CURSOR_FAIL_TRUST'):
        code = 1
    else:
        code = subprocess.run(value('--command'), shell=True, env=env).returncode
    Path(os.environ['CURSOR_REMOTE_HOME'], 'exit-code').write_text(str(code))
    reply({'terminal': {'handle': 'term_remote_fixture'}})
elif args[:2] == ['terminal', 'wait']:
    assert value('--environment') == 'fixture-environment'
    assert value('--terminal') == 'term_remote_fixture'
    assert value('--for') == 'exit'
    code = int(Path(os.environ['CURSOR_REMOTE_HOME'], 'exit-code').read_text())
    wait = {'satisfied': True, 'status': 'exited', 'exitCode': code}
    if os.environ.get('CURSOR_WAIT_MODE') == 'timeout':
        wait.update(satisfied=False, status='running', exitCode=None)
    elif os.environ.get('CURSOR_WAIT_MODE') == 'unknown':
        del wait['exitCode']
    reply({'wait': wait})
elif args[:2] == ['terminal', 'close']:
    assert value('--environment') == 'fixture-environment'
    assert value('--terminal') == 'term_remote_fixture'
    reply({'close': {'ptyKilled': True}})
elif args[:2] == ['orchestration', 'worker-start']:
    assert value('--on') == 'fixture-environment'
    assert value('--worktree') == 'path:/srv/example.repo/work tree.v1'
    marker = Path(os.environ['CURSOR_REMOTE_HOME'], '.cursor/projects/srv-example-repo-work tree-v1/.workspace-trusted')
    data = json.loads(marker.read_text())
    assert data['workspacePath'] == '/srv/example.repo/work tree.v1'
    from datetime import datetime
    datetime.strptime(data['trustedAt'], '%Y-%m-%dT%H:%M:%SZ')
    assert not Path(os.environ['HOME'], '.cursor/projects/srv-example-repo-work tree-v1').exists()
    reply({'state': 'dispatched'})
else:
    sys.exit(99)
STUB
: > "$CURSOR_TEST_LOG"
launch --on fixture-environment --name fixture --repo /srv/example.repo --base-branch origin/main > "$tmp/result"
python3 - "$CURSOR_TEST_LOG" <<'PYTEST'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1])]
assert [call[:2] for call in calls] == [['worktree', 'create'], ['worktree', 'set'], ['terminal', 'create'], ['terminal', 'wait'], ['terminal', 'close'], ['terminal', 'create'], ['terminal', 'wait'], ['terminal', 'close'], ['orchestration', 'worker-start']]
assert '--base-branch' in calls[0]
assert '/srv/example.repo/work tree.v1' in calls[2][calls[2].index('--command') + 1]
PYTEST
echo 'PASS: remote worktree is trusted in the remote HOME before dispatch'
for selector in id:abc path:/srv/example.repo; do
  : > "$CURSOR_TEST_LOG"
  CURSOR_EXPECT_REPO="$selector" launch --on fixture-environment --name fixture --repo "$selector" > "$tmp/result"
  echo "PASS: remote repo selector $selector is passed through unchanged"
done
: > "$CURSOR_TEST_LOG"
launch --on fixture-environment --name fixture --repo /srv/example.repo > "$tmp/result"
python3 - "$CURSOR_TEST_LOG" <<'PYTEST'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1])]
assert '--base-branch' not in calls[0]
PYTEST
echo 'PASS: remote creation uses the remote default base without local git access'
: > "$CURSOR_TEST_LOG"
launch --on fixture-environment --worktree-path '/srv/example.repo/work tree.v1' > "$tmp/result"
! grep -q 'worktree.*,.*create' "$CURSOR_TEST_LOG"
echo 'PASS: existing remote worktree is trusted before dispatch'
: > "$CURSOR_TEST_LOG"
if CURSOR_FAIL_CREATE=1 launch --on fixture-environment --name fixture --repo /srv/example.repo --base-branch origin/main > "$tmp/result" 2>&1; then
  echo 'FAIL: failed remote creation was accepted' >&2; exit 1
else
  test "$?" -eq 17
fi
grep -q 'fixture create failed' "$tmp/result"
grep -q 'fixture create stderr' "$tmp/result"
if grep -Eq 'terminal|worker-start' "$CURSOR_TEST_LOG"; then
  echo 'FAIL: failed remote worktree creation continued to trust or dispatch' >&2; exit 1
fi
echo 'PASS: failed remote worktree creation prints diagnostics and preserves exit status before trust or dispatch'
: > "$CURSOR_TEST_LOG"
if CURSOR_FAIL_TRUST=1 launch --on fixture-environment --worktree-path '/srv/example.repo/work tree.v1' > "$tmp/result" 2>&1; then
  echo 'FAIL: failed remote trust was accepted' >&2; exit 1
fi
grep -q 'remote workspace trust did not complete successfully' "$tmp/result"
! grep -q 'worker-start' "$CURSOR_TEST_LOG"
echo 'PASS: failed remote trust stops dispatch'
for mode in timeout unknown; do
  : > "$CURSOR_TEST_LOG"
  if CURSOR_WAIT_MODE="$mode" launch --on fixture-environment --worktree-path '/srv/example.repo/work tree.v1' > "$tmp/result" 2>&1; then
    echo "FAIL: $mode remote trust completion was accepted" >&2; exit 1
  fi
  grep -q 'remote workspace trust did not complete successfully' "$tmp/result"
  ! grep -q 'worker-start' "$CURSOR_TEST_LOG"
  echo "PASS: $mode remote trust completion stops dispatch"
done
: > "$CURSOR_TEST_LOG"
rm "$CURSOR_REMOTE_HOME/bin/agent"
if launch --on fixture-environment --worktree-path '/srv/example.repo/work tree.v1' > "$tmp/result" 2>&1; then
  echo 'FAIL: missing remote agent CLI was accepted' >&2; exit 1
fi
grep -q 'required CLI agent' "$tmp/result"
! grep -q 'worker-start' "$CURSOR_TEST_LOG"
echo 'PASS: missing remote agent CLI stops dispatch and names the CLI'
printf ' \n' > "$tmp/spec"; : > "$CURSOR_TEST_LOG"
if launch --worktree-path /tmp/fixture > "$tmp/result" 2>&1; then
  echo 'FAIL: blank spec was accepted' >&2; exit 1
fi
grep -q 'spec file is empty' "$tmp/result"
test ! -s "$CURSOR_TEST_LOG"
echo 'PASS: blank spec is refused before any Orca call'
: > "$CURSOR_TEST_LOG"
printf 'fixture brief\n' > "$tmp/spec"
printf 'import sys\nsys.exit(3)\n' > "$USAGE_GATE_CLI"
if launch >"$tmp/result" 2>&1; then
  echo 'FAIL: a usage gate refusal still started a worker' >&2; exit 1
fi
grep -q 'refused by the usage gate' "$tmp/result"
test ! -s "$CURSOR_TEST_LOG"
echo 'PASS: usage gate refusal stops before any Orca call'
echo 'PASS: 27 tests'
