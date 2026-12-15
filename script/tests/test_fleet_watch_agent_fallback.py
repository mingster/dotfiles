"""With no picked agent, fleet-watch starts on Claude (provider priority 2026-11-16), never Grok."""
import importlib.util
import tempfile
import unittest
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

REPO = 'acme/app'


def arg(command, flag):
    return command[command.index(flag) + 1]


class AgentFallback(unittest.TestCase):
    def config(self, **scan):
        root = tempfile.mkdtemp()
        return {'issue_scan': {'run': 'run_x', 'from_terminal': 'term_c', 'repo_roots': {REPO: root},
                               'role': 'fullstack-dev', **scan}}

    def test_issue_start_falls_back_to_claude(self):
        # Builder starts omit --agent so worker-startup.sh picks once after placement (#2374).
        command = fw.build_issue_start_command(self.config(), REPO, {'number': 4, 'body': 'x'})
        self.assertNotIn('--agent', command)

    def test_rework_start_falls_back_to_claude(self):
        # Builder rework omits --agent so worker-startup.sh picks once after placement (#2374).
        pr = {'number': 4, 'headRefOid': 'a' * 40, 'comments': []}
        command = fw.build_rework_start_command(self.config(), REPO, pr)
        self.assertNotIn('--agent', command)

    def sweep(self, pick, **scan):
        """(--agent, --model) of the sweep one pass starts, and the roles it asked the gate for."""
        starts, asked = [], []
        fw.issue_scan_try_backlog_sweep(
            self.config(**scan), {}, 1000.0, [REPO], 0, 'local', {'occupied': 0}, 0, [],
            lambda command: starts.append(command) or 0, None,
            lambda role, **_kw: asked.append(role) or {'selected': {'provider': pick[0], 'model': pick[1]}},
        )
        return [(arg(c, '--agent'), arg(c, '--model')) for c in starts], asked

    def test_sweep_takes_the_role_pick_not_the_builder_pair(self):
        for agent, model in (('grok', 'grok-m'), ('cursor', 'm1'), ('claude', 'sonnet')):
            with self.subTest(agent=agent):
                self.assertEqual(self.sweep(('antigravity', 'gemini-m'), agent=agent, model=model),
                                 ([('antigravity', 'gemini-m')], ['architect-pm']))

    def test_configured_sweep_pair_wins_without_a_pick(self):
        self.assertEqual(self.sweep(('antigravity', 'gemini-m'), sweep_agent='claude', sweep_model='opus'),
                         ([('claude', 'opus')], []))

    def test_half_a_configured_sweep_pair_uses_the_pick(self):
        for half in ({'sweep_agent': 'claude'}, {'sweep_model': 'opus'}):
            with self.subTest(half=half):
                self.assertEqual(self.sweep(('antigravity', 'gemini-m'), **half)[0], [('antigravity', 'gemini-m')])


if __name__ == '__main__':
    unittest.main()
