"""#3440: a verifier picked on the coordinator's own Antigravity headroom is always started with a host it can use.
Unpinned, placement could put it on a remote host with no Antigravity left, and the usage gate refused it every pass.

Run: python3 script/tests/fleet-watch-verifier-placement.test.py"""
import importlib.util
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT = Path(__file__).resolve().parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_verifier_placement', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

HEAD = 'a' * 40
GEMINI = 'gemini-4-neon-high'


def agy(headroom):
    return {'provider': 'antigravity', 'model': GEMINI, 'headroom': headroom,
            'verdict': 'allowed' if headroom else 'blocked', 'eligible': bool(headroom)}


def pick_with(headroom):
    """What usage-gate.py pick answers for a Claude Opus builder on a host with this much Antigravity left."""
    if headroom:
        return {'selected': agy(headroom), 'candidates': [agy(headroom)]}
    fable = {'provider': 'claude', 'model': 'fable', 'verdict': 'allowed', 'headroom': 60.0,
             'eligible': False, 'excluded_family': True, 'same_family_fallback': True}
    return {'selected': fable, 'candidates': [agy(0.0), fable]}


class VerifierPlacementTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='fw-verifier-placement-')
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        env = mock.patch.dict(os.environ, {'AGY_UNAVAILABLE_STATE': str(self.tmp / 'agy-unavailable.json')})
        env.start()
        self.addCleanup(env.stop)

    def run_pass(self, headroom, files=('script/a.py',), **config):
        """One babysit pass over one Claude-built PR. Returns (start commands, report lines, log bits)."""
        root = self.tmp / 'repo'
        root.mkdir(exist_ok=True)
        cfg = {
            'local_host': 'coord',
            'host_caps': {'coord': 2, 'hosta': 2, 'hostb': 2},
            'worker_placement': {'order': ['coord', 'hosta', 'hostb']},
            'babysit': {
                'enabled': True, 'repos': ['o/r'], 'startup': str(self.tmp / 'worker-startup.sh'),
                'run': 'run_1', 'from_terminal': 'term_1', 'repo_roots': {'o/r': str(root)},
            },
            **config,
        }
        row = {
            'number': 42, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'headRefName': 'feat-42',
            'title': 'feat', 'body': 'Builder: agent=claude model=opus', 'labels': [],
            'files': [{'path': path} for path in files], 'comments': [],
        }
        started = []

        def pick(role, avoid_family=None, avoid_provider=None, no_ui=False, host=None):
            return pick_with(headroom.get(host or 'coord', 0.0))

        def start(cmd):
            started.append(cmd)
            self.brief = Path(cmd[cmd.index('--spec') + 1]).read_text()  # removed once the start returns
            return fw.BabysitStartResult(0, '', 'dsp_1')

        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_open_now', return_value='OPEN'), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False), \
                mock.patch.object(fw, 'live_verifier_for_pr', return_value=False):
            _notices, lines, bits = fw.babysit_pass(
                cfg, {}, [], dry_run=False, now=time.time(), pr_fetch=lambda _repo: [row], pick=pick,
                start_worker=start, owner_check=lambda *_a, **_kw: '', sibling_fetch=lambda _cfg: [],
            )
        return started, lines, bits

    def assert_start(self, result, agent, model, host):
        """One verifier started with this agent and model, pinned to `host` (None: --local-only)."""
        started, lines, bits = result
        self.assertEqual(len(started), 1, (lines, bits))
        cmd = started[0]
        self.assertEqual((cmd[cmd.index('--agent') + 1], cmd[cmd.index('--model') + 1]), (agent, model))
        self.assertEqual('--local-only' in cmd, host is None, cmd)
        self.assertEqual(cmd[cmd.index('--on') + 1] if '--on' in cmd else None, host, cmd)

    def test_only_the_coordinator_has_headroom_starts_there(self):
        self.assert_start(self.run_pass({'coord': 41.0}), 'antigravity', GEMINI, None)

    def test_a_remote_host_with_headroom_is_pinned(self):
        self.assert_start(self.run_pass({'coord': 41.0, 'hostb': 70.0}), 'antigravity', GEMINI, 'hostb')

    def test_simulator_pr_takes_the_remote_hosts_own_model(self):
        self.assert_start(
            self.run_pass({'coord': 41.0}, files=('ios/App.swift',), ios_hosts=['hosta']), 'claude', 'fable', 'hosta')
        self.assertIn('Tag the Verdict same-family-different-model', self.brief)

    def test_simulator_pr_stays_on_a_coordinator_that_has_simulators(self):
        self.assert_start(
            self.run_pass({'coord': 41.0}, files=('ios/App.swift',), ios_hosts=['coord', 'hosta']),
            'antigravity', GEMINI, None)

    def test_a_host_that_cannot_run_the_pr_is_never_pinned(self):
        self.assert_start(
            self.run_pass({'coord': 41.0, 'hostb': 70.0}, files=('android/A.kt',), android_hosts=['hosta']),
            'claude', 'fable', 'hosta')
        self.assert_start(
            self.run_pass({'coord': 41.0, 'hostb': 70.0}, host_caps={'coord': 2, 'hosta': 2, 'hostb': 0}),
            'antigravity', GEMINI, None)

    def test_a_standing_verifier_still_goes_first(self):
        routed = []
        with mock.patch.object(fw, 'standing_settings', return_value={**fw.STANDING_DEFAULTS, 'enabled': True}), \
                mock.patch.object(fw, 'standing_route', side_effect=lambda *a, **_kw: routed.append(a) or 'assigned'):
            started, lines, _bits = self.run_pass({'coord': 41.0, 'hostb': 70.0})
        self.assertEqual((len(routed), started), (1, []), lines)

    def test_no_host_can_take_the_pr_starts_nothing(self):
        started, lines, bits = self.run_pass({'coord': 41.0}, files=('ios/App.swift',), ios_hosts=[])
        self.assertEqual(started, [])
        self.assertTrue(any('no-verifier-host' in line for line in lines), lines)
        self.assertIn('verifier_host_fail=42', bits)

    def test_a_fleet_without_remote_hosts_is_left_to_placement(self):
        started, _lines, _bits = self.run_pass(
            {'coord': 41.0}, host_caps={'coord': 2}, worker_placement={'order': ['coord']})
        self.assertEqual(len(started), 1)
        self.assertFalse({'--on', '--local-only'} & set(started[0]))


if __name__ == '__main__':
    unittest.main()
