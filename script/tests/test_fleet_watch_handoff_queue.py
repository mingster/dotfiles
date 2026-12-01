"""#2243: a start Orca refuses with consumer_fenced is queued for handoff-runner.sh, once per kind and target."""
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
_env_spec = importlib.util.spec_from_file_location('fleet_watch_test_env', Path(__file__).parent / 'fleet_watch_test_env.py')
fleet_env = importlib.util.module_from_spec(_env_spec)
_env_spec.loader.exec_module(fleet_env)

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import test_fleet_watch_park as park  # noqa: E402
from test_fleet_watch_park import HEAD, REPO, issue_row, scan_config  # noqa: E402

FENCED = fw.BabysitStartResult(1, 'consumer_fenced: worker-start needs the coordinator bound to the Run')


def queued(path):
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text(encoding='utf-8').splitlines() if line.strip()]


class HandoffQueue(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_open_handoff_is_queued_again_after_the_retry_interval(self):
        # Review FAIL on PR 2265: the runner drops a deferred or failed start, so fleet-watch queues it again while open.
        with tempfile.TemporaryDirectory() as root:
            queue = Path(root) / 'q.jsonl'
            state = {'open_handoffs': {'verifier|%s#7' % REPO: {'kind': 'verifier', 'repo': REPO, 'number': 7,
                                                                 'command': ['bash', 'worker-startup.sh']}}}
            self.assertEqual(fw.enqueue_handoffs(state, queue, 0), ['verifier|%s#7' % REPO])
            retry = fw.HANDOFF_REQUEUE_SECONDS
            self.assertEqual(fw.enqueue_handoffs(state, queue, retry - 1), [], 'not inside the interval')
            self.assertEqual(fw.enqueue_handoffs(state, queue, retry), ['verifier|%s#7' % REPO])
            self.assertEqual(len(queued(queue)), 2)
            del state['open_handoffs']['verifier|%s#7' % REPO]
            self.assertEqual(fw.enqueue_handoffs(state, queue, 3 * retry), [], 'a settled handoff is not queued')

    def test_fenced_issue_start_is_queued_once_and_still_printed(self):
        with tempfile.TemporaryDirectory() as root:
            queue = Path(root) / 'handoff-queue.jsonl'
            state = {'issue_scan_backlog_sweep_at': 1}
            common = dict(
                pr_fetch=lambda _repo: [],
                list_issues=lambda _repo: [issue_row(5, '2026-01-01T00:00:00Z')],
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda _c: FENCED,
            )
            notices, _log = fw.issue_scan_pass(scan_config(root), state, 1, [], **common)
            self.assertTrue(str(notices[0]).startswith('handoff issue %s#5' % REPO), notices)
            self.assertIsInstance(notices[0], fw.Urgent)
            self.assertEqual(fw.enqueue_handoffs(state, queue, 1), ['issue|%s#5' % REPO])
            fw.issue_scan_pass(scan_config(root), state, 2, [], **common)
            self.assertEqual(fw.enqueue_handoffs(state, queue, 2), [], 'queued once per kind and target')
            lines = queued(queue)
            self.assertEqual(len(lines), 1, lines)
            entry = lines[0]
            self.assertEqual((entry['key'], entry['kind'], entry['repo'], entry['number']),
                             ('issue|%s#5' % REPO, 'issue', REPO, 5))
            self.assertNotIn('--from', entry['command'])
            self.assertIn('--run', entry['command'])
            self.assertTrue(entry['command'][-1] and any('worker-startup.sh' in part for part in entry['command']))
            self.assertIn(fw.shlex.join(entry['command']), str(notices[0]), 'the queue holds the command the line prints')

    def test_fenced_verifier_start_is_queued(self):
        with tempfile.TemporaryDirectory() as root:
            state = {}
            notices, _lines, _log, _starts = park.VerifierPark('pass_with').pass_with(state, FENCED, root, HEAD, 1)
            self.assertTrue(str(notices[0]).startswith('handoff verifier %s#7' % REPO), notices)
            queue = Path(root) / 'q.jsonl'
            self.assertEqual(fw.enqueue_handoffs(state, queue, 1), ['verifier|%s#7' % REPO])
            self.assertIn('--run', queued(queue)[0]['command'])

    def test_new_head_queues_the_new_command_under_the_same_key(self):
        with tempfile.TemporaryDirectory() as root:
            queue, state = Path(root) / 'q.jsonl', {}
            fw.handoff_notice(state, 1, 'verifier', REPO, 7, FENCED.reason, ['bash', 'ws.sh', '--spec', 'head-a'])
            fw.enqueue_handoffs(state, queue, 1)
            fw.handoff_notice(state, 2, 'verifier', REPO, 7, FENCED.reason, ['bash', 'ws.sh', '--spec', 'head-b'])
            fw.enqueue_handoffs(state, queue, 2)
            lines = queued(queue)
            self.assertEqual([line['key'] for line in lines], ['verifier|%s#7' % REPO] * 2)
            self.assertEqual(lines[-1]['command'][-1], 'head-b', 'the runner keeps the last line per key')

    def test_other_parked_starts_are_not_queued(self):
        with tempfile.TemporaryDirectory() as root:
            queue, state = Path(root) / 'q.jsonl', {}
            fw.handoff_notice(state, 1, 'verifier', REPO, 7, 'some other error', ['bash', 'ws.sh'])
            self.assertEqual(fw.enqueue_handoffs(state, queue, 1), [])
            self.assertFalse(queue.exists())

    def test_queue_sits_beside_the_state_file_unless_overridden(self):
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop('HANDOFF_QUEUE_FILE', None)
            self.assertEqual(fw.handoff_queue_path('/x/y/fleet-watch.state.json'), Path('/x/y/handoff-queue.jsonl'))
        with patch.dict(os.environ, {'HANDOFF_QUEUE_FILE': '/tmp/q.jsonl'}):
            self.assertEqual(fw.handoff_queue_path('/x/y/s.json'), Path('/tmp/q.jsonl'))

    def test_failed_write_leaves_the_entry_unqueued(self):
        with tempfile.TemporaryDirectory() as root:
            blocker = Path(root) / 'file'
            blocker.write_text('x')
            state = {}
            fw.handoff_notice(state, 1, 'issue', REPO, 5, FENCED.reason, ['bash', 'ws.sh'])
            self.assertEqual(fw.enqueue_handoffs(state, blocker / 'q.jsonl', 1), [])
            self.assertEqual(fw.enqueue_handoffs(state, Path(root) / 'q.jsonl', 2), ['issue|%s#5' % REPO])


if __name__ == '__main__':
    unittest.main()
