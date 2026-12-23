#!/usr/bin/env python3
"""#2867: a live worker idle at its prompt with unread mail older than 2 minutes raises one parked_unread alert."""
import importlib.util
import json
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)
from fleet_watch_test_env import isolated_main_env

spec = importlib.util.spec_from_file_location('fleet_watch_parked_unread', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

NOW = 1_796_000_000
CONFIG = {'runs': [{'id': 'run_1', 'terminal': 'term_coord'}], 'local_host': 'mac-a'}
FIXTURES = Path(__file__).parent / 'fixtures' / 'fleet-watch' / 'quiet_ready'


def screen(name):
    return (FIXTURES / (name + '.txt')).read_text()


PARKED = screen('turn_finished')
SPINNER = screen('spinner_no_tool')
TOOL = screen('tool_running')


def mail(mid='msg_1', age=600, to='dispatch:ctx_p', read=0, sender='run:run_1', **extra):
    return {'id': mid, 'from_handle': sender, 'to_handle': to, 'subject': 'Approved: go ahead', 'type': 'handoff',
            'read': read, 'created_at': fw.utc_stamp(NOW - age), 'delivered_at': None, **extra}


def row(did='ctx_p', **extra):
    r = {'dispatchId': did, 'taskId': 'task_p', 'runId': 'run_1', 'state': 'ready', 'liveness': 'live',
         'terminal': 'term_p', 'terminalState': 'active', 'agent': 'claude/claude-opus-5-6',
         'workspace': 'repo-id::/work/dev 1'}
    fw._set_row_host(r, {})
    r.update(extra)
    return r


class Fleet:
    """Fake orca: one screen, and one inbox per host. `after` runs once the first screen read returned."""

    def __init__(self):
        self.screen = PARKED
        self.inbox = {'': [mail()]}
        self.calls = []
        self.fail = set()
        self.after = None

    def __call__(self, *args):
        self.calls.append(args)
        env = args[args.index('--environment') + 1] if '--environment' in args else ''
        if args[:2] in self.fail:
            raise fw.OrcaReadError('read failed')
        if args[:2] == ('orchestration', 'inbox'):
            return {'messages': self.inbox.get(env, [])}
        if args[:2] == ('terminal', 'read'):
            shown = self.screen
            if self.after:
                self.after, change = None, self.after
                change()
            return {'terminal': {'tail': shown.split('\n')}}
        raise AssertionError('unexpected orca call: %r' % (args,))


class ParkedUnread(unittest.TestCase):
    def setUp(self):
        self.fleet, self.state, self.naps = Fleet(), {}, []

    def run_pass(self, now=NOW, rows=None):
        with patch.object(fw, 'environment_name_by_id', return_value={'env_1': 'mac-b'}):
            return fw.parked_unread_pass(CONFIG, self.state, now, [row()] if rows is None else rows, self.fleet,
                                         sleep=self.naps.append)

    def test_parked_worker_raises_one_urgent_alert_with_recovery(self):
        notices = self.run_pass()
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertTrue(notices[0].startswith('HIGH parked_unread ctx_p on mac-a in /work/dev 1:'), notices[0])
        self.assertIn('msg_1', notices[0])
        self.assertNotIn('\n', notices[0])
        command = notices[0].split('; recover: ', 1)[1]
        words = shlex.split(command)
        self.assertTrue(words[1].endswith('/release-worker.sh') and Path(words[1]).exists(), words)
        self.assertEqual(words[2:5], ['--live', 'ctx_p', '&&'])
        self.assertEqual(words[5:], [
            'orca', 'orchestration', 'worker-start', '--run', 'run_1', '--task', 'task_p', '--retry-of', 'ctx_p',
            '--worktree', 'path:/work/dev 1', '--agent', 'claude', '--model', 'claude-opus-5-6', '--environment', 'local'])

    def test_it_only_reads_and_never_types_into_a_terminal(self):
        self.run_pass()
        self.assertEqual({c[:2] for c in self.fleet.calls}, {('orchestration', 'inbox'), ('terminal', 'read')})

    def test_busy_screens_raise_nothing(self):
        no_footer = SPINNER.replace(' · esc to interrupt', '')
        self.assertNotIn('esc to interrupt', no_footer)
        for name, text in (('spinner', SPINNER), ('tool', TOOL), ('spinner without the footer', no_footer)):
            with self.subTest(name):
                self.fleet.screen = text
                self.assertEqual(self.run_pass(), [])

    def test_unknown_screen_other_agent_or_failed_read_raises_nothing(self):
        self.fleet.screen = 'Do you want to proceed?\n❯ 1. Yes\n  2. No'
        self.assertEqual(self.run_pass(), [])
        self.fleet.screen = PARKED
        self.assertEqual(self.run_pass(rows=[row(agent='codex/gpt')]), [])
        self.fleet.fail = {('terminal', 'read')}
        self.assertEqual(self.run_pass(), [])

    def test_mail_under_two_minutes_raises_nothing(self):
        self.fleet.inbox[''] = [mail(age=119)]
        self.assertEqual(self.run_pass(), [])
        self.fleet.inbox[''] = [mail(age=121)]
        self.assertEqual(len(self.run_pass()), 1)

    def test_read_own_and_other_workers_mail_do_not_count(self):
        self.fleet.inbox[''] = [mail(read=1), mail('msg_2', sender='term_p'), mail('msg_3', to='dispatch:ctx_other')]
        self.assertEqual(self.run_pass(), [])

    def test_mail_addressed_to_the_terminal_counts(self):
        self.fleet.inbox[''] = [mail(to='term_p')]
        self.assertEqual(len(self.run_pass()), 1)

    def test_finished_or_unread_host_row_is_skipped(self):
        self.assertEqual(self.run_pass(rows=[row(terminalState='released')]), [])
        self.assertEqual(self.run_pass(rows=[row(_host_read=False)]), [])

    def test_a_worker_that_picks_the_mail_up_during_the_check_is_not_reported(self):
        self.fleet.after = lambda: setattr(self.fleet, 'screen', SPINNER)
        self.assertEqual(self.run_pass(), [])
        self.fleet.screen = PARKED
        self.fleet.after = lambda: self.fleet.inbox.update({'': [mail(read=1)]})
        self.assertEqual(self.run_pass(), [])
        self.assertEqual(len(self.naps), 2)

    def test_cooldown_then_repeat_while_still_parked(self):
        self.assertEqual(len(self.run_pass()), 1)
        self.state = json.loads(json.dumps(self.state))
        self.assertEqual(self.run_pass(NOW + 300), [])
        self.assertEqual(self.run_pass(NOW + fw.PARKED_UNREAD_REPEAT_SECONDS - 1), [])
        self.assertEqual(len(self.run_pass(NOW + fw.PARKED_UNREAD_REPEAT_SECONDS)), 1)

    def test_reading_the_mail_clears_the_cooldown_and_a_failed_read_keeps_it(self):
        self.run_pass()
        self.fleet.fail = {('orchestration', 'inbox')}
        self.assertEqual(self.run_pass(NOW + 60), [])
        self.assertIn('ctx_p', self.state['parked_unread'])
        self.fleet.fail = set()
        self.fleet.inbox[''] = [mail(read=1)]
        self.run_pass(NOW + 120)
        self.assertEqual(self.state['parked_unread'], {})
        self.fleet.inbox[''] = [mail('msg_9')]
        self.assertEqual(len(self.run_pass(NOW + 180)), 1)

    def test_a_malformed_inbox_keeps_the_cooldown(self):
        self.run_pass()
        for bad in ({}, 'text', None):
            self.fleet.inbox[''] = bad
            self.assertEqual(self.run_pass(NOW + 60), [])
            self.assertEqual(self.state['parked_unread'], {'ctx_p': NOW})

    def test_a_dispatch_gone_from_the_inventory_leaves_the_book(self):
        self.run_pass()
        self.run_pass(NOW + 60, rows=[])
        self.assertEqual(self.state['parked_unread'], {})

    def test_remote_worker_uses_its_own_host(self):
        self.fleet.inbox = {'env_1': [mail()]}
        remote = row(_host='env_1', _host_terminal='term_r', _host_workspace='r2::/remote/wt', terminal='')
        notices = self.run_pass(rows=[remote])
        self.assertEqual(len(notices), 1)
        self.assertIn('ctx_p on mac-b in /remote/wt:', notices[0])
        # usage-gate-hook.py refuses a direct remote worker-start, so the start script is named.
        words = shlex.split(notices[0].split('; recover: ', 1)[1])[5:]
        self.assertEqual(words[0], 'bash')
        self.assertTrue(words[1].endswith('/start-remote-worker.sh') and Path(words[1]).exists(), words)
        self.assertEqual(words[2:], [
            '--run', 'run_1', '--task', 'task_p', '--retry-of', 'ctx_p', '--worktree', 'path:/remote/wt',
            '--agent', 'claude', '--model', 'claude-opus-5-6', '--on', 'mac-b'])
        self.assertTrue(all(c[c.index('--environment') + 1] == 'env_1' for c in self.fleet.calls))

    def test_a_row_without_start_details_prints_the_inspect_command(self):
        notices = self.run_pass(rows=[row(taskId='')])
        self.assertIn('recover: orca orchestration worker-show --dispatch ctx_p', notices[0])
        self.assertNotIn('release-worker.sh', notices[0])


class MainPass(unittest.TestCase):
    def test_the_pass_delivers_the_alert(self):
        delivered = []
        with tempfile.TemporaryDirectory() as directory:
            config, state = Path(directory) / 'config.json', Path(directory) / 'state.json'
            config.write_text(json.dumps(CONFIG))
            inventory = {'messages': [], 'workers': [], 'alive': {'run_1': True}, 'leads': {}}
            with isolated_main_env(directory), \
                    patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                    patch.object(fw, 'rpc', return_value={}), \
                    patch.object(fw, 'read_orca_inventory', return_value=inventory), \
                    patch.object(fw, 'environment_name_by_id', return_value={}), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'pr_notices', return_value=[]), \
                    patch.object(fw, 'usage_notices', return_value=[]), \
                    patch.object(fw, 'parked_unread_pass', return_value=[fw.Urgent('HIGH parked_unread x')]), \
                    patch.object(fw, 'deliver_notices', side_effect=lambda c, s, n, *a, **k: delivered.extend(n)):
                self.assertEqual(fw.main(), 0)
        self.assertIn('HIGH parked_unread x', delivered)


if __name__ == '__main__':
    unittest.main()
