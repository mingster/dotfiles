"""#2611: the coordinator run is a local run whose terminal Orca still has.

A `peer:` handle is another host's coordinator and is never chosen. A run whose terminal Orca no longer
has is dropped, and the next local run is tried. Any other terminal check error gives unread.
"""
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
from test_fleet_watch_scan import fw  # noqa: E402

GONE = 'term_gone'


def run(rid, handle, stamp, objective='ordinary coordinator objective'):
    return {'id': rid, 'coordinator_handle': handle, 'updated_at': stamp, 'objective': objective}


NEWEST_LOCAL = run('run_new', 'term_live_new', '2026-12-14T00:00:00')
OLDER_LOCAL = run('run_old', 'term_live_old', '2026-12-01T00:00:00')
PEER = run('run_peer', 'peer:peerconv_other_host', '2026-12-15T00:00:00')
GONE_NEWEST = run('run_gone', GONE, '2026-12-15T00:00:00')


class Harness:
    """Fake Orca for read_coordinator_run. `gone` and `broken` are terminal handles that fail the check."""

    def __init__(self, runs, gone=(), broken=(), list_error=None):
        self.runs = runs
        self.gone = set(gone)
        self.broken = set(broken)
        self.list_error = list_error
        self.shows = []
        self.shown = {}  # what run-show answers

    def pages(self, *command):
        if self.list_error:
            raise self.list_error
        yield {'runs': self.runs}

    def rpc(self, *args):
        if args[:2] == ('terminal', 'show'):
            handle = args[-1]
            self.shows.append(handle)
            if handle in self.gone:
                raise fw.TerminalNotFound('terminal_not_found')
            if handle in self.broken:
                raise self.broken_error
            return {'handle': handle}
        if args[:2] == ('orchestration', 'run-show'):
            return self.shown
        raise AssertionError(args)

    def read(self):
        with patch.object(fw, 'list_pages', side_effect=self.pages), patch.object(fw, 'rpc', side_effect=self.rpc):
            return fw.read_coordinator_run()


class Choosing(unittest.TestCase):
    def test_newest_local_run_with_a_live_terminal_is_chosen(self):
        harness = Harness([OLDER_LOCAL, NEWEST_LOCAL])
        status, chosen = harness.read()
        self.assertEqual(status, 'run')
        self.assertEqual(chosen['id'], 'run_new')
        self.assertEqual(chosen['terminal'], 'term_live_new')
        self.assertEqual(harness.shows, ['term_live_new'])

    def test_peer_run_is_never_chosen_even_when_newest(self):
        harness = Harness([PEER, OLDER_LOCAL])
        status, chosen = harness.read()
        self.assertEqual((status, chosen['id']), ('run', 'run_old'))
        self.assertNotIn('peer:peerconv_other_host', harness.shows)

    def test_only_peer_runs_gives_no_run_and_no_terminal_check(self):
        harness = Harness([PEER])
        self.assertEqual(harness.read(), ('no-run', None))
        self.assertEqual(harness.shows, [])

    def test_peer_run_is_skipped_by_select(self):
        self.assertIsNone(fw.select_coordinator_run([PEER]))
        self.assertEqual(fw.select_coordinator_run([PEER, OLDER_LOCAL])['id'], 'run_old')

    def test_mail_watch_and_recorder_runs_are_still_skipped(self):
        wake = run('run_wake', 'term_wake', '2026-12-15T00:00:00', fw.MAIL_WAKE_OBJECTIVE_PREFIX + ' bot')
        scratch = run('run_scratch', 'term_scratch', '2026-12-15T00:00:00', fw.RECORDER_SCRATCH_OBJECTIVE)
        harness = Harness([scratch, wake, OLDER_LOCAL])
        status, chosen = harness.read()
        self.assertEqual((status, chosen['id']), ('run', 'run_old'))
        self.assertEqual(harness.shows, ['term_live_old'])


class GoneTerminals(unittest.TestCase):
    def test_gone_newest_run_is_refused_and_the_next_local_run_is_chosen(self):
        harness = Harness([GONE_NEWEST, NEWEST_LOCAL, OLDER_LOCAL], gone=[GONE])
        status, chosen = harness.read()
        self.assertEqual((status, chosen['id']), ('run', 'run_new'))
        self.assertEqual(harness.shows, [GONE, 'term_live_new'])

    def test_gone_newest_then_peer_then_live_run_skips_the_peer(self):
        harness = Harness([GONE_NEWEST, PEER, OLDER_LOCAL], gone=[GONE])
        status, chosen = harness.read()
        self.assertEqual((status, chosen['id']), ('run', 'run_old'))
        self.assertEqual(harness.shows, [GONE, 'term_live_old'])

    def test_every_local_terminal_gone_gives_no_run(self):
        harness = Harness([GONE_NEWEST, OLDER_LOCAL], gone=[GONE, 'term_live_old'])
        self.assertEqual(harness.read(), ('no-run', None))
        self.assertEqual(harness.shows, [GONE, 'term_live_old'])


class ErrorsAreUnread(unittest.TestCase):
    def test_terminal_check_error_is_unread_and_no_other_run_is_chosen(self):
        harness = Harness([NEWEST_LOCAL, OLDER_LOCAL], broken=['term_live_new'])
        harness.broken_error = fw.OrcaReadError('orca CLI failed')
        self.assertEqual(harness.read(), ('unread', None))
        self.assertEqual(harness.shows, ['term_live_new'])

    def test_terminal_check_timeout_is_unread_and_no_other_run_is_chosen(self):
        harness = Harness([NEWEST_LOCAL, OLDER_LOCAL], broken=['term_live_new'])
        harness.broken_error = subprocess.TimeoutExpired(['orca', 'terminal', 'show'], 15)
        self.assertEqual(harness.read(), ('unread', None))
        self.assertEqual(harness.shows, ['term_live_new'])

    def test_run_show_naming_an_unchecked_terminal_is_unread(self):
        for handle in ('peer:peerconv_other_host', GONE):
            with self.subTest(handle=handle):
                harness = Harness([NEWEST_LOCAL, OLDER_LOCAL])
                harness.shown = {'run': {'id': 'run_new', 'coordinator_handle': handle}}
                self.assertEqual(harness.read(), ('unread', None))
                self.assertEqual(harness.shows, ['term_live_new'])

    def test_run_list_error_is_unread(self):
        harness = Harness([NEWEST_LOCAL], list_error=fw.OrcaReadError('orca CLI failed'))
        self.assertEqual(harness.read(), ('unread', None))
        self.assertEqual(harness.shows, [])


if __name__ == '__main__':
    unittest.main()
