"""#2997: a pass whose coordinator terminal is gone must not look healthy while its workers still run.

Every test runs main() against a fake orca CLI, so the exit code, the log, the alert and the exact Orca commands are real.
"""
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()  # before any test sets HOME

ROOT = Path(__file__).resolve().parents[2]

# Answers from $FAKE_ORCA (a JSON file) and appends each command to $FAKE_CALLS.
FAKE_ORCA = r'''
import json, os, sys
args = [a for a in sys.argv[1:] if a != '--json']
world = json.load(open(os.environ['FAKE_ORCA']))
with open(os.environ['FAKE_CALLS'], 'a') as f:
    f.write(' '.join(args) + '\n')

def reply(result):
    print(json.dumps({'ok': True, 'result': result}))
    sys.exit(0)

def refuse(code):
    print(json.dumps({'ok': False, 'error': {'code': code, 'message': code}}))
    sys.exit(1)

def value(flag):
    return args[args.index(flag) + 1]

verb = args[:2]
if verb == ['orchestration', 'run-list']:
    reply({'runs': world['runs']})
if verb == ['terminal', 'show']:
    refuse('terminal_handle_stale')
if verb == ['orchestration', 'task-list']:
    reply({'tasks': []})
if verb == ['orchestration', 'worker-list']:
    rows = world['workers'].get(value('--run'), [])
    if rows == 'unreadable':
        refuse('runtime_error')
    reply({'workers': rows})
if verb == ['terminal', 'list']:
    reply({'terminals': world.get('host_terminals', [])})
if verb == ['orchestration', 'worker-show']:
    reply({'dispatchId': value('--dispatch'), 'agentTerminalHandle': 'term_remote'})
refuse('unexpected_command')
'''


def run_row(rid, handle, stamp='2026-12-26T00:00:00'):
    return {'id': rid, 'coordinator_handle': handle, 'updated_at': stamp, 'objective': 'ordinary objective'}


def worker(dispatch, live=True):
    return {'dispatchId': dispatch, 'taskId': 'task_' + dispatch, 'state': 'ready' if live else 'released',
            'outcome': 'in_progress' if live else 'succeeded', 'liveness': 'live' if live else 'exited',
            'terminalState': 'active' if live else 'released', 'host': 'local'}


REMOTE = {'dispatchId': 'ctx_remote', 'taskId': 'task_r', 'state': 'ready', 'host': 'otherhost',
          'server': 'otherhost', 'stage': 'server_record'}


class StaleCoordinator(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        (self.dir / 'orca.py').write_text(FAKE_ORCA)
        self.alerts = self.dir / 'alerts'
        bin_dir = self.dir / 'bin'
        bin_dir.mkdir()
        # The desktop alert on macOS; the text is the last argument.
        self.osascript = bin_dir / 'osascript'
        self.osascript.write_text('#!/bin/sh\nfor last; do :; done\nprintf "%s\\n" "$last" >> "$ALERTS"\n')
        self.osascript.chmod(self.osascript.stat().st_mode | stat.S_IXUSR)
        self.config = self.dir / 'config.json'
        self.config.write_text('{}')
        self.state = self.dir / 'state.json'
        self.log = self.dir / 'fw.log'
        self.env = dict(os.environ, HOME=str(self.dir), ALERTS=str(self.alerts),
                        PATH='%s%s%s' % (bin_dir, os.pathsep, os.environ['PATH']),
                        ORCA_CLI_COMMAND='%s %s' % (sys.executable, self.dir / 'orca.py'),
                        FAKE_ORCA=str(self.dir / 'world.json'), FAKE_CALLS=str(self.dir / 'calls'),
                        FLEET_WATCH_LOG_PATH=str(self.log))

    def world(self, runs, workers, **more):
        (self.dir / 'world.json').write_text(json.dumps(dict(more, runs=runs, workers=workers)))

    def run_pass(self):
        return subprocess.run(
            [sys.executable, str(ROOT / 'script' / 'fleet-watch.py'), '--config', str(self.config), '--state', str(self.state)],
            env=self.env, capture_output=True, text=True, timeout=60)

    def alert_lines(self):
        """Alerts raised so far: one ALERT line each in the pass log."""
        return [line for line in self.log.read_text().splitlines() if ' ALERT ' in line]

    def test_live_worker_alerts_once_and_exits_1_every_pass(self):
        self.world([run_row('run_a', 'term_dead')], {'run_a': [worker('ctx_1'), worker('ctx_2', live=False)]})
        first, second = self.run_pass(), self.run_pass()
        self.assertEqual((first.returncode, second.returncode), (1, 1), first.stderr + second.stderr)
        passes = [line for line in self.log.read_text().splitlines() if ' no coordinator run; ' in line]
        self.assertEqual(len(passes), 2)
        for line in passes:
            self.assertIn('stale_run=run_a terminal=term_dead live_workers=1', line)
        self.assertNotIn('pass ok', self.log.read_text())
        self.assertEqual(len(self.alert_lines()), 1)
        self.assertIn('run_a', self.alert_lines()[0])
        self.assertIn('term_dead', self.alert_lines()[0])
        if sys.platform == 'darwin':
            self.assertEqual(len(self.alerts.read_text().splitlines()), 1)

    def test_nothing_is_started_stopped_or_rebound(self):
        self.world([run_row('run_a', 'term_dead')], {'run_a': [worker('ctx_1')]})
        self.run_pass()
        verbs = {' '.join(line.split()[:2]) for line in (self.dir / 'calls').read_text().splitlines()}
        self.assertLessEqual(verbs, {'orchestration run-list', 'terminal show', 'orchestration task-list',
                                     'orchestration worker-list'})

    def test_no_live_worker_still_exits_0_with_no_alert_and_no_state_write(self):
        self.world([run_row('run_a', 'term_dead')], {'run_a': [worker('ctx_2', live=False)]})
        done = self.run_pass()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('no coordinator run', self.log.read_text())
        self.assertEqual(self.alert_lines(), [])
        self.assertFalse(self.state.exists())

    def test_a_second_stale_run_gets_its_own_alert(self):
        self.world([run_row('run_a', 'term_dead')], {'run_a': [worker('ctx_1')]})
        self.run_pass()
        self.world([run_row('run_a', 'term_dead'), run_row('run_b', 'term_dead_b')],
                   {'run_a': [worker('ctx_1')], 'run_b': [worker('ctx_3')]})
        self.assertEqual(self.run_pass().returncode, 1)
        self.assertEqual(len(self.alert_lines()), 2)
        self.assertIn('run_b', self.alert_lines()[1])

    def test_unreadable_worker_list_is_not_healthy_and_not_an_alert(self):
        self.world([run_row('run_a', 'term_dead')], {'run_a': 'unreadable'})
        done = self.run_pass()
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertIn('stale_run=run_a terminal=term_dead live_workers=unread', self.log.read_text())
        self.assertEqual(self.alert_lines(), [])

    def test_remote_worker_counts_only_while_its_terminal_is_on_its_host(self):
        self.world([run_row('run_a', 'term_dead')], {'run_a': [REMOTE]}, host_terminals=[{'handle': 'term_remote'}])
        self.assertEqual(self.run_pass().returncode, 1)
        self.world([run_row('run_a', 'term_dead')], {'run_a': [REMOTE]}, host_terminals=[])
        self.assertEqual(self.run_pass().returncode, 0)

    @unittest.skipUnless(sys.platform == 'darwin', 'the desktop alert is macOS only')
    def test_a_failed_desktop_alert_is_tried_again(self):
        good = self.osascript.read_text()
        self.osascript.write_text('#!/bin/sh\nexit 1\n')
        self.world([run_row('run_a', 'term_dead')], {'run_a': [worker('ctx_1')]})
        self.run_pass()
        self.osascript.write_text(good)
        self.run_pass()
        self.run_pass()
        self.assertEqual(len(self.alerts.read_text().splitlines()), 1)


if __name__ == '__main__':
    unittest.main()
