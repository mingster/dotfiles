"""#2287: rework and fixer starts for a sensitive PR pick with sensitive=True and carry --sensitive."""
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

    def test_fixer_command_carries_sensitive_but_the_verifier_does_not(self):
        args = ('fix', 'claude', 'm', None)
        self.assertIn('--sensitive', self.build(fw.build_babysit_command, 'Fix the payments ledger', *args))
        self.assertNotIn('--sensitive', self.build(fw.build_babysit_command, 'Fix a typo', *args))
        self.assertNotIn('--sensitive', self.build(
            fw.build_babysit_command, 'Fix the payments ledger', 'verifier', 'claude', 'm', ('codex', 'gpt')))


if __name__ == '__main__':
    unittest.main()
