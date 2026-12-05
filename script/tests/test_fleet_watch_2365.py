"""#2365: fleet-watch passes --bounded and --no-ui on its own."""
import importlib.util
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402  keeps log lines off ~/.orca/logs (#1864)
from test_fleet_watch_park import REPO, scan_config  # noqa: E402
from test_fleet_watch_1730 import BIG_CODE, UI_CODE, pr  # noqa: E402
import test_fleet_watch_1778 as t1778  # noqa: E402
from test_fleet_watch_1730 import scan_config as babysit_config  # noqa: E402

spec = importlib.util.spec_from_file_location('fleet_watch_2365', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)


def issue(title, *labels, body=''):
    return {'number': 7, 'title': title, 'body': body, 'labels': [{'name': n} for n in labels]}


class TaskFitWiring(unittest.TestCase):
    def command(self, row):
        route = ('fullstack-dev-small', 'grok', 'grok-4.7', '')
        with patch.object(fw, '_issue_scan_repo_root', return_value='/work/app'):
            return fw.build_issue_start_command(scan_config('/work/app'), REPO, row, None, route)

    def test_issue_start_carries_bounded_only_for_a_small_non_sensitive_issue(self):
        self.assertIn('--bounded', self.command(issue('Fix a typo', 'size:S')))
        self.assertNotIn('--bounded', self.command(issue('Fix a typo')))
        sensitive = self.command(issue('Fix the payments ledger', 'size:S'))
        self.assertIn('--sensitive', sensitive)
        self.assertNotIn('--bounded', sensitive)

    def test_pick_role_passes_the_task_fit_flags(self):
        seen = []

        def run(command, **_kwargs):
            seen.append(command)
            return types.SimpleNamespace(stdout='{"selected": {"provider": "grok", "model": "grok-4.7"}}')

        fw.pick_role('fullstack-dev', run=run, bounded=True)
        fw.pick_role('qa-sdet', run=run, avoid_family='claude', no_ui=True)
        fw.pick_role('qa-sdet', run=run, avoid_family='claude')
        self.assertIn('--bounded', seen[0])
        self.assertIn('--no-ui', seen[1])
        self.assertNotIn('--no-ui', seen[2])

    def test_babysit_verifier_pick_passes_no_ui_only_for_a_pr_without_ui_files(self):
        for files, want in ((BIG_CODE, True), (UI_CODE, False),
                            ([{'path': 'ios/App.swift', 'additions': 300, 'deletions': 1}], False)):
            asked = []

            def pick(role, **kwargs):
                asked.append(kwargs.get('no_ui', False))
                return {'selected': {'provider': 'copilot', 'model': 'gpt-6-luna', 'eligible': True}}

            with tempfile.TemporaryDirectory() as root:
                fw.babysit_pass(babysit_config(root), {}, [], pr_fetch=lambda _r: [pr(1, files)],
                                start_worker=lambda _c: fw.BabysitStartResult(0), pick=pick,
                                owner_check=lambda _pr, **_kw: None)
            self.assertEqual(asked, [want], files)

    def test_a_refused_copilot_verifier_is_not_offered_copilot_again_at_that_head(self):
        asked, state = [], {}

        def pick(role, **kwargs):
            asked.append(kwargs.get('no_ui', False))
            return {'selected': {'provider': 'copilot', 'model': 'gpt-6-luna', 'eligible': True}}

        with tempfile.TemporaryDirectory() as root:
            for _ in range(2):
                fw.babysit_pass(babysit_config(root), state, [], pr_fetch=lambda _r: [pr(1, BIG_CODE)],
                                start_worker=lambda _c: fw.BabysitStartResult(3, 'refused by the usage gate'),
                                pick=pick, owner_check=lambda _pr, **_kw: None)
        self.assertEqual(asked, [True, False])


class PlacedStart(t1778.Base):
    def test_a_remote_start_is_picked_again_on_the_host_it_runs_on(self):
        issue_row = t1778.ready(1)
        issue_row['labels'].append({'name': 'size:S'})
        asked = []

        def pick(role, **kwargs):
            asked.append((role, kwargs.get('host'), kwargs.get('bounded', False)))
            agent = 'grok' if kwargs.get('host') else 'antigravity'
            return {'selected': {'provider': agent, 'model': 'm-' + agent, 'eligible': True}}

        def admit(host, _cfg, _workers):
            if host == 'local':
                return {'admitted': False, 'reason': 'load per core too high'}
            return {'admitted': True, 'occupied': 0, 'cap': 4}

        cfg = t1778.DotfilesFirstDoesNotBlock.remote_config(self)
        with patch.object(fw, '_host_maps_repo', return_value=True):
            _notices, log, starts = self.scan(cfg, {'issue_scan_backlog_sweep_at': t1778.NOW}, {t1778.APP: [issue_row], t1778.DOTS: []},
                                              admit=admit, repo_id_lookup=lambda _h, _r: 'id_remote', pick_fn=pick)
        self.assertEqual(len(starts), 1, log)
        command = starts[0]
        host = command[command.index('--on') + 1]
        self.assertEqual(asked, [('fullstack-dev-small', None, True), ('fullstack-dev-small', host, True)])
        self.assertEqual(command[command.index('--agent') + 1], 'grok')
        self.assertIn('--bounded', command)

    def test_a_spill_to_a_host_without_grok_takes_that_hosts_pick(self):
        issue_row = t1778.ready(1)
        issue_row['labels'].append({'name': 'size:S'})

        def pick(_role, **kwargs):
            agent = 'antigravity' if kwargs.get('host') else 'grok'
            return {'selected': {'provider': agent, 'model': 'm-' + agent, 'eligible': True}}

        def admit(host, _cfg, _workers):
            if host == 'local':
                return {'admitted': False, 'reason': 'load per core too high'}
            return {'admitted': True, 'occupied': 0, 'cap': 4}

        cfg = t1778.DotfilesFirstDoesNotBlock.remote_config(self)
        with patch.object(fw, '_host_maps_repo', return_value=True), patch.object(fw, '_grok_host', return_value=False):
            _notices, log, starts = self.scan(cfg, {'issue_scan_backlog_sweep_at': t1778.NOW},
                                              {t1778.APP: [issue_row], t1778.DOTS: []},
                                              admit=admit, repo_id_lookup=lambda _h, _r: 'id_remote', pick_fn=pick)
        self.assertEqual(len(starts), 1, log)
        self.assertEqual(starts[0][starts[0].index('--agent') + 1], 'antigravity')


class BusyGrokSlot(unittest.TestCase):
    def test_a_busy_grok_slot_moves_the_scan_to_the_next_builder(self):
        def run(command, **_kwargs):
            if 'check' in command:
                return types.SimpleNamespace(returncode=3, stdout='{"verdict": "blocked", "reason": "one live grok worker per host"}')
            self.assertIn('--avoid-provider', command)
            return types.SimpleNamespace(returncode=0, stdout='{"selected": {"provider": "claude", "model": "sonnet"}}')

        config = {'issue_scan': {'agent': 'grok', 'model': 'grok-4.7'}}
        self.assertTrue(fw.default_issue_scan_gate(config, run=run))
        self.assertEqual(config['issue_scan']['agent'], 'claude')


if __name__ == '__main__':
    unittest.main()
