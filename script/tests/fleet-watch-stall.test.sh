#!/usr/bin/env bash
# No orca: a recorded own worker stalls, is restarted once, then parked. Others are not stopped.
# A silent worker on another host is nudged on its own host, then escalated, and never stopped (#2996).
set -euo pipefail
# Keep fixture lines out of ~/.orca/logs/fleet-watch.log (#1864).
if [ -z "$(printf %s "${FLEET_WATCH_LOG_PATH:-}" | tr -d '[:space:]')" ]; then
  FLEET_WATCH_LOG_PATH="$(mktemp -d "${TMPDIR:-/tmp}/fleet-watch-test-log.XXXXXX")/fleet-watch-test.log"
  export FLEET_WATCH_LOG_PATH
  trap 'rm -rf "${FLEET_WATCH_LOG_PATH%/*}"' EXIT
fi
path_no_asdf=$(printf '%s\n' "${PATH//:/$'\n'}" | grep -v '/\.asdf/shims$' | paste -sd: -)
PYTHON=$(PATH="$path_no_asdf" type -P python3 2>/dev/null || true)
[ -x "$PYTHON" ] || PYTHON="$(ASDF_DATA_DIR="${ASDF_DATA_DIR:-$HOME/.asdf}" asdf which python3 2>/dev/null || true)"
[ -x "$PYTHON" ] || { echo "missing python3" >&2; exit 1; }
"$PYTHON" - "$(cd "$(dirname "$0")/.." && pwd)" <<'PY'
import importlib.util
import json
import os
import pathlib
import sys
import tempfile
import unittest
from unittest.mock import patch

root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location('fleet_watch', root / 'fleet-watch.py')
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)

_spec_env = importlib.util.spec_from_file_location('fleet_watch_test_env', root / 'tests' / 'fleet_watch_test_env.py')
_fwe = importlib.util.module_from_spec(_spec_env)
_spec_env.loader.exec_module(_fwe)
isolated_main_env = _fwe.isolated_main_env

T0 = 1_700_000_000  # unix seconds so lastOutputAt ms exceeds 1e12


def live_worker():
    # Shape from `orca orchestration worker-list --run <run> --full --json` (Nov 2026);
    # PR 629 and branch match this worktree (`gh pr list --head mingster/fsd-watchdog-fold`).
    return {
        'dispatchId': 'disp1',
        'taskId': 'task_stall_fixture',
        'runId': 'r1',
        'terminalState': 'retained',
        'dispatchStatus': 'dispatched',
        'agentTerminalHandle': 'term_w',
        'githubPullRequestNumber': 629,
        'headRefName': 'mingster/fsd-watchdog-fold',
        'agent': 'claude',
        'resource': {
            'worktreeId': '5c45d9ec-0d77-4c92-859f-bda6af348340::/srv/orca/workspaces/example/fsd-watchdog-fold',
        },
        'projection': {
            'host': {'kind': 'local', 'id': 'local'},
            'provider': {'id': 'claude', 'model': None},
            'outcome': 'in_progress',
            'liveness': {'verdict': 'idle'},
        },
    }


class Stall(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = pathlib.Path(self.tmp.name)
        self.log_path = self.home / 'fleet-watch-test.log'

    def test_own_stall_restarts_once_then_parks(self):
        calls = []
        gh_calls = []
        # last output 3000s before pass at T0+4000 -> idle 3000s > 30 min (STALL_IDLE_LIMIT)
        term_ms = int((T0 + 1000) * 1000)
        clock = {'now': T0 + 4000}

        def rpc(*args):
            calls.append(args)
            if args[1] == 'inbox':
                return {'messages': []}
            if args[1] == 'worker-list':
                return {'workers': [live_worker()], 'page': {'hasMore': False}}
            if args[:2] == ('terminal', 'list'):
                return {'terminals': [{'handle': 'term_w', 'lastOutputAt': term_ms}]}
            return {}

        def fake_gh(command):
            gh_calls.append(list(command))
            return 0

        backup_stamp = self.home / 'stamp'
        backup_stamp.write_text('x')
        os.utime(backup_stamp, (T0 + 4000 - 700, T0 + 4000 - 700))

        config = self.home / 'config.json'
        state = self.home / 'state.json'
        config.write_text(json.dumps({
            'runs': [{'id': 'r1', 'terminal': 'tcoord', 'waiter_pattern': 'waiter-r1'}],
            'worker_stall': {'label_repo': 'owner/repo', 'label_cooldown_seconds': 0},
            'backup': {'stamp': str(backup_stamp), 'issue_repo': 'owner/repo'},
        }))
        state.write_text(json.dumps({'own_dispatches': {'disp1': {'kind': 'verifier'}}}))

        with isolated_main_env(str(self.home)), \
                patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                patch.object(watch, 'rpc', side_effect=rpc), \
                patch.object(watch, 'run_gh', side_effect=fake_gh), \
                patch.object(watch, 'pr_notices', return_value=[]), \
                patch.object(watch, 'usage_notices', return_value=[]), \
                patch.object(watch, 'deliver_notices', return_value=None), \
                patch.object(watch.time, 'time', side_effect=lambda: clock['now']):
            watch.main()
            watch.main()
            clock['now'] = T0 + 4000 + 31 * 60
            watch.main()

        stops = [c for c in calls if c[:4] == ('orchestration', 'worker-stop', '--dispatch', 'disp1')]
        starts = [
            c for c in calls
            if len(c) >= 2 and c[0] == 'bash' and str(c[1]).endswith('worker-startup.sh')
        ]
        self.assertEqual(len(stops), 1)
        self.assertEqual(len(starts), 1)
        self.assertIn('--task', starts[0])
        self.assertIn('task_stall_fixture', starts[0])
        self.assertIn('--run', starts[0])
        self.assertIn('r1', starts[0])
        self.assertIn('--retry-of', starts[0])
        self.assertIn('--worktree', starts[0])
        self.assertIn('5c45d9ec-0d77-4c92-859f-bda6af348340::/srv/orca/workspaces/example/fsd-watchdog-fold', starts[0])
        self.assertIn('--agent', starts[0])
        self.assertIn('claude', starts[0])
        self.assertNotIn('--terminal', starts[0])
        self.assertIn('--from', starts[0])
        self.assertIn('tcoord', starts[0])
        self.assertNotIn('worker-start', starts[0])
        edits = [c for c in gh_calls if len(c) >= 3 and c[:3] == ['gh', 'pr', 'edit']]
        self.assertFalse(any('needs-elon' in c for c in edits))
        log = self.log_path.read_text()
        self.assertIn('stall_restart=disp1', log)
        self.assertIn('stall_parked=disp1', log)
        self.assertIn('backup_stale', log)

    def test_startup_failed_own_worker_is_retried_once(self):
        calls = []
        failed = live_worker()
        failed['dispatchStatus'] = 'failed'
        failed['terminalState'] = 'released'
        failed['projection'] = dict(failed['projection'], stage={'detail': 'agent_readiness'}, outcome='failed')

        def rpc(*args):
            calls.append(args)
            if args[1] == 'inbox':
                return {'messages': []}
            if args[1] == 'worker-list':
                return {'workers': [failed], 'page': {'hasMore': False}}
            if args[:2] == ('terminal', 'list'):
                return {'terminals': []}
            return {}

        config = self.home / 'config.json'
        state = self.home / 'state.json'
        config.write_text(json.dumps({
            'runs': [{'id': 'r1', 'terminal': 'tcoord', 'waiter_pattern': 'waiter-r1'}],
            'worker_stall': {'label_repo': 'owner/repo', 'label_cooldown_seconds': 0},
        }))
        state.write_text(json.dumps({'own_dispatches': {'disp1': {'kind': 'verifier'}}}))

        with isolated_main_env(str(self.home)), \
                patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                patch.object(watch, 'rpc', side_effect=rpc), \
                patch.object(watch, 'run_gh', return_value=0), \
                patch.object(watch, 'pr_notices', return_value=[]), \
                patch.object(watch, 'usage_notices', return_value=[]), \
                patch.object(watch, 'deliver_notices', return_value=None), \
                patch.object(watch.time, 'time', return_value=T0 + 4000):
            watch.main()
            watch.main()
            watch.main()

        releases = [c for c in calls if c[:4] == ('orchestration', 'worker-release', '--dispatch', 'disp1')]
        starts = [c for c in calls if len(c) >= 2 and c[0] == 'bash' and str(c[1]).endswith('worker-startup.sh')]
        self.assertEqual(len(releases), 1)
        self.assertEqual(len(starts), 1, 'one retry, a repeat pass does not fire it again')
        self.assertIn('--retry-of', starts[0])
        self.assertEqual(self.log_path.read_text().count('startup_retry=disp1'), 1)

    def test_no_worker_stop_without_stall_config(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if args[1] == 'inbox':
                return {'messages': []}
            if args[1] == 'worker-list':
                return {'workers': [], 'page': {'hasMore': False}}
            if args[:2] == ('terminal', 'list'):
                return {'terminals': []}
            return {}

        config = self.home / 'config.json'
        state = self.home / 'state.json'
        config.write_text(json.dumps({
            'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'w'}],
        }))

        with isolated_main_env(str(self.home)), \
                patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                patch.object(watch, 'rpc', side_effect=rpc), \
                patch.object(watch, 'pr_notices', return_value=[]), \
                patch.object(watch, 'usage_notices', return_value=[]), \
                patch.object(watch, 'deliver_notices', return_value=None), \
                patch.object(watch.time, 'time', return_value=T0):
            watch.main()

        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))

    def test_silent_remote_worker_is_nudged_on_its_host_then_escalated_and_never_stopped(self):
        # #2996. Rows recorded from Orca on 2026-12-26, ids and host names replaced: the coordinator's row for a
        # worker on another host has no terminal, and the worker's own host lists its terminal and output time.
        calls, delivered = [], []
        clock = {'now': T0}
        host_terminal = {'handle': 'term_host_b', 'title': '#77|fullstack-dev', 'connected': True, 'verdict': 'live',
                         'lastOutputAt': int((T0 - 31 * 60) * 1000), 'worktreePath': '/w/dev-77'}
        coordinator_row = {'dispatchId': 'ctx_remote', 'taskId': 'task_remote', 'state': 'ready', 'host': 'host-b',
                           'asOf': '2026-12-25T17:49:45Z'}
        host_row = {'dispatchId': 'ctx_remote', 'taskId': 'task_remote', 'state': 'ready', 'outcome': 'in_progress',
                    'liveness': 'live', 'agent': 'claude/claude-opus-5-6', 'terminal': 'term_host_b',
                    'terminalState': 'active', 'workspace': 'repo-b::/w/dev-77', 'host': 'local',
                    'coordinatedFrom': 'host-a'}

        def rpc(*args):
            calls.append(args)
            remote = '--environment' in args
            if args[:2] == ('environment', 'list'):
                return {'environments': [{'id': 'env-b', 'name': 'host-b'}]}
            if args[1] == 'inbox':
                return {'messages': []}
            if args[1] == 'worker-list':
                return {'workers': [host_row if remote else coordinator_row]}
            if args[1] == 'worker-show':
                return dict(host_row, stage='input_accepted') if remote else dict(coordinator_row, stage='server_record')
            if args[:2] == ('terminal', 'list'):
                return {'terminals': [host_terminal] if remote else []}
            return {}

        config = self.home / 'config.json'
        state = self.home / 'state.json'
        config.write_text(json.dumps({
            'runs': [{'id': 'r1', 'terminal': 'tcoord', 'waiter_pattern': 'waiter-r1'}],
            'worker_stall': {'label_repo': 'owner/repo', 'label_cooldown_seconds': 0},
        }))

        with isolated_main_env(str(self.home)), \
                patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                patch.object(watch, 'rpc', side_effect=rpc), \
                patch.object(watch, 'run_gh', return_value=0), \
                patch.object(watch, 'issue_label_names_or_none', return_value=[]), \
                patch.object(watch, 'pr_notices', return_value=[]), \
                patch.object(watch, 'usage_notices', return_value=[]), \
                patch.object(watch, 'deliver_notices', side_effect=lambda _c, _s, new, *a, **k: delivered.extend(new)), \
                patch.object(watch.time, 'time', side_effect=lambda: clock['now']):
            watch.main()
            sends = [c for c in calls if c[:2] == ('terminal', 'send')]
            self.assertEqual(len(sends), 1, sends)
            self.assertEqual(sends[0][2:4], ('--terminal', 'term_host_b'))
            self.assertEqual(sends[0][-2:], ('--environment', 'host-b'))
            self.assertIn('no terminal output for 31 minutes', sends[0][5])
            self.assertTrue(any('past its size L nudge budget of 30 min; nudged in its terminal' in n
                                for n in delivered), delivered)
            # The nudge itself prints on the worker's screen. Fifteen minutes on, nothing else has.
            host_terminal['lastOutputAt'] = int((T0 + 5) * 1000)
            clock['now'] = T0 + 15 * 60
            watch.main()

        urgent = [n for n in delivered if 'past its size L urgent budget of 45 min' in n]
        self.assertEqual(len(urgent), 1, delivered)
        self.assertIsInstance(urgent[0], watch.Urgent)
        self.assertIn('checkout on another host, not read', urgent[0])
        self.assertEqual(len([c for c in calls if c[:2] == ('terminal', 'send')]), 1)
        stopped = [c for c in calls if c[0] == 'bash' or any(
            word in c for word in ('worker-stop', 'worker-release', 'close', 'interrupt', 'kill'))]
        self.assertEqual(stopped, [])
        log = self.log_path.read_text()
        self.assertIn('budget_nudge=ctx_remote', log)
        self.assertIn('budget_urgent=ctx_remote:silence', log)


if __name__ == '__main__':
    unittest.main(argv=['x'], verbosity=1)
PY
