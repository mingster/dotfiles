"""#2287: rework and fixer starts for a sensitive PR carry --sensitive, and the rework starts on the sensitive pick."""
import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402  keeps log lines off ~/.orca/logs (#1864)
from test_fleet_watch_park import REPO, scan_config  # noqa: E402

spec = importlib.util.spec_from_file_location('fleet_watch_2287', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)


def config():
    cfg = scan_config('/work/app')
    cfg['babysit'] = {'enabled': True, 'startup_script': '/x/worker-startup.sh', 'run': 'run_x',
                      'from_terminal': 'term_coord', 'repo_roots': {REPO: '/work/app'}}
    return cfg


def pr(title):
    return {'number': 7, 'headRefOid': 'a' * 40, 'headRefName': 'b', 'title': title, 'body': ''}


class SensitiveStarts(unittest.TestCase):
    def build(self, fn, title, *args):
        with patch.object(fw, 'pr_base_ref', return_value='main'), \
                patch.object(fw, '_issue_scan_repo_root', return_value='/work/app'):
            return fn(config(), REPO, pr(title), *args)

    def test_rework_command_carries_sensitive_only_for_a_sensitive_pr(self):
        self.assertIn('--sensitive', self.build(fw.build_rework_start_command, 'Fix the payments ledger'))
        self.assertNotIn('--sensitive', self.build(fw.build_rework_start_command, 'Fix a typo'))

    def test_sensitive_rework_starts_on_the_sensitive_pick_not_the_config_agent(self):
        cfg = config()
        cfg['issue_scan'].update({'agent': 'antigravity', 'model': 'gemini'})
        with patch.object(fw, 'pr_base_ref', return_value='main'), \
                patch.object(fw, '_issue_scan_repo_root', return_value='/work/app'):
            plain = fw.build_rework_start_command(cfg, REPO, pr('Fix the payments ledger'))
            picked = fw.build_rework_start_command(
                cfg, REPO, pr('Fix the payments ledger'), None, ('claude', 'claude-sonnet-5-5-medium', ''))
        self.assertNotIn('--agent', plain)
        self.assertNotIn('--model', plain)
        self.assertIn('--sensitive', plain)
        self.assertEqual(picked[picked.index('--agent') + 1], 'claude')
        self.assertEqual(picked[picked.index('--model') + 1], 'claude-sonnet-5-5-medium')
        self.assertNotIn('--route-override', picked)

    def test_fixer_command_carries_sensitive_but_the_verifier_does_not(self):
        args = ('fix', 'claude', 'm', None)
        self.assertIn('--sensitive', self.build(fw.build_babysit_command, 'Fix the payments ledger', *args))
        self.assertNotIn('--sensitive', self.build(fw.build_babysit_command, 'Fix a typo', *args))
        self.assertNotIn('--sensitive', self.build(
            fw.build_babysit_command, 'Fix the payments ledger', 'verifier', 'claude', 'm', ('codex', 'gpt')))


if __name__ == '__main__':
    unittest.main()
