"""#2262: Grok's weekly limit screen blocks Grok in the usage gate for a week, and fleet-watch feeds a Grok worker's
screen to the gate, so the coordinator no longer marks it by hand."""
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines and the Grok block off the real paths

spec = importlib.util.spec_from_file_location('fleet_watch_2262', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
ug = fw._sibling('usage_gate_family', 'usage-gate.py')

NOW = 1_700_000_000.0
WEEK = 7 * 86400
SCREEN = ('╭──────────────────────────────╮\n'
          '│ You hit your weekly limit.   │\n'
          '│ Upgrade tier                 │\n'
          '│ Buy more credits             │\n'
          '│ Try Again                    │\n'
          '╰──────────────────────────────╯')
QUOTE = ("The worker died on the limit screen ('You hit your weekly limit. Upgrade tier / Buy more credits / "
         "Try Again'). usage-gate check --provider grok said allowed because Grok has no usage API.")


def orca_screen(text):
    return json.dumps({'result': {'terminal': {'screen': text}}})


class UsageGateWeeklyLimit(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.tmp.name, 'grok-exhausted.json')

    def tearDown(self):
        self.tmp.cleanup()

    def test_the_weekly_limit_screen_blocks_grok_for_a_week(self):
        self.assertEqual(ug.record_grok_exhausted(SCREEN, now=NOW, path=self.path), NOW + WEEK)
        self.assertEqual(ug.grok_blocked_until(NOW + WEEK - 60, self.path), NOW + WEEK)
        self.assertIsNone(ug.grok_blocked_until(NOW + WEEK + 1, self.path))

    def test_a_402_still_blocks_one_hour(self):
        self.assertEqual(ug.record_grok_exhausted('402 Payment Required: usage balance exhausted', now=NOW,
                                                  path=self.path), NOW + 3600)

    def test_a_later_402_does_not_shorten_the_weekly_block(self):
        ug.record_grok_exhausted(SCREEN, now=NOW, path=self.path)
        self.assertEqual(ug.record_grok_exhausted('402 Payment Required', now=NOW + 60, path=self.path), NOW + WEEK)
        self.assertEqual(ug.grok_blocked_until(NOW + 7200, self.path), NOW + WEEK)

    def test_quoted_issue_text_is_not_the_screen(self):
        self.assertIsNone(ug.record_grok_exhausted(QUOTE, now=NOW, path=self.path))
        self.assertFalse(os.path.exists(self.path))

    def test_weekly_only_ignores_a_402_on_a_screen(self):
        self.assertIsNone(ug.record_grok_exhausted('usage balance exhausted', now=NOW, path=self.path, weekly_only=True))

    def test_the_cli_blocks_grok_for_a_week_and_check_refuses(self):
        old = ug.GROK_BLOCK_FILE
        ug.GROK_BLOCK_FILE = self.path
        try:
            import contextlib
            import io
            with contextlib.redirect_stdout(io.StringIO()), mock.patch('sys.stdin', io.StringIO(SCREEN)):
                self.assertEqual(ug.main(['exhausted', '--agent', 'grok']), 0)
            until = ug.grok_blocked_until(ug.time.time() + 6 * 86400, self.path)
            self.assertIsNotNone(until)
        finally:
            ug.GROK_BLOCK_FILE = old


class FleetWatchFeedsTheScreen(unittest.TestCase):
    def setUp(self):
        self.path = os.environ['USAGE_GATE_GROK_FILE']
        if os.path.exists(self.path):
            os.remove(self.path)

    def tearDown(self):
        if os.path.exists(self.path):
            os.remove(self.path)

    def worker(self, agent='grok', terminal='term_g'):
        return {'dispatchId': 'ctx_g', 'agent': agent, 'terminal': terminal, 'status': 'running'}

    def test_a_grok_worker_on_the_limit_screen_blocks_grok_without_the_coordinator(self):
        reads = []
        until = fw.grok_weekly_limit_watch({}, [self.worker()], now=NOW,
                                           read=lambda t, e: (reads.append(t), orca_screen(SCREEN))[1])
        self.assertEqual(reads, ['term_g'])
        self.assertEqual(until, NOW + WEEK)
        self.assertEqual(ug.grok_blocked_until(NOW + 3600, self.path), NOW + WEEK)

    def test_a_screen_still_showing_next_pass_does_not_push_the_block_later(self):
        fw.grok_weekly_limit_watch({}, [self.worker()], now=NOW, read=lambda t, e: orca_screen(SCREEN))
        self.assertIsNone(fw.grok_weekly_limit_watch({}, [self.worker()], now=NOW + 3600,
                                                     read=lambda t, e: orca_screen(SCREEN)))
        self.assertIsNone(ug.grok_blocked_until(NOW + WEEK + 1, self.path))

    def test_a_working_grok_screen_or_another_agent_blocks_nothing(self):
        self.assertIsNone(fw.grok_weekly_limit_watch({}, [self.worker()], now=NOW, read=lambda t, e: orca_screen(QUOTE)))
        self.assertIsNone(fw.grok_weekly_limit_watch({}, [self.worker(agent='claude')], now=NOW,
                                                     read=lambda t, e: orca_screen(SCREEN)))
        self.assertFalse(os.path.exists(self.path))

    def test_an_unreadable_terminal_is_skipped(self):
        def fail(_t, _e):
            raise RuntimeError('gone')
        self.assertIsNone(fw.grok_weekly_limit_watch({}, [self.worker()], now=NOW, read=fail))


if __name__ == '__main__':
    unittest.main()
