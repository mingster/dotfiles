"""#2569: a CONFLICTING or DIRTY open PR emits one digest line per head and mails its builder once."""
import importlib.util
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env as fleet_env  # noqa: E402  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parent.parent.parent
spec = importlib.util.spec_from_file_location('fleet_watch', ROOT / 'script/fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_park import REPO, scan_config  # noqa: E402

HEAD = 'a' * 40
NEXT = 'b' * 40


def quiet_config():
    cfg = scan_config('/tmp/unused-conflict-root')
    cfg['issue_scan']['repo_roots'] = {}
    return cfg


def pr(head=HEAD, mergeable='CONFLICTING', status='DIRTY', body='Closes #5\n', number=9):
    return {
        'number': number, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head,
        'headRefName': 'me/issue-5', 'mergeable': mergeable, 'mergeStateStatus': status,
        'body': body, 'comments': [], 'labels': [], 'statusCheckRollup': [],
    }


def builder(issue=5, terminal='term_builder', role='fullstack-dev', **extra):
    row = {
        'terminal': terminal, 'dispatchId': 'ctx_' + terminal, 'role': role,
        'workerState': 'running', '_repo': REPO, '_task_title': '#%d|%s' % (issue, role),
    }
    row.update(extra)
    return row


def conflict_lines(notices):
    return [str(n) for n in notices if str(n).startswith('CONFLICTING:')]


class ConflictingPrAlert(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def run_pass(self, prs, state=None, workers=(), notify=None):
        state = {} if state is None else state
        state.setdefault('issue_scan_backlog_sweep_at', 1)
        mails = []

        def send(terminal, text):
            mails.append((terminal, text))
            return True if notify is None else notify(terminal, text)

        def unexpected_rpc(*args):
            raise fw.OrcaReadError('unexpected %s' % (args,))

        with patch.object(fw, 'rpc', side_effect=unexpected_rpc):
            notices, _bits = fw.issue_scan_pass(
                quiet_config(), state, 1, list(workers),
                pr_fetch=lambda _r: prs, list_issues=lambda _r: [],
                gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda _c: 0, act=lambda _c: 0, notify_worker=send,
            )
        return conflict_lines(notices), mails, state

    def test_conflicting_or_dirty_emits_one_line_and_mails_the_issue_builder(self):
        workers = [
            builder(),
            builder(terminal='term_other'),
            builder(terminal='term_qa', role='qa-sdet'),
            builder(issue=8, terminal='term_else'),
            builder(terminal='term_foreign', _repo='other/repo'),
        ]
        for row in (
            pr(),
            pr(mergeable='UNKNOWN', status='DIRTY'),
            pr(mergeable='CONFLICTING', status='CLEAN'),
            pr(body='Closes: #5\n'),
        ):
            lines, mails, _state = self.run_pass([row], workers=workers)
            self.assertEqual(lines, [
                'CONFLICTING: %s #9 %s needs merge with origin/main' % (REPO, HEAD[:8]),
            ])
            self.assertEqual(
                sorted(terminal for terminal, _text in mails),
                ['term_builder', 'term_other'],
            )
            self.assertTrue(all(text == lines[0] for _terminal, text in mails))

    def test_mergeable_clean_and_unknown_stay_quiet(self):
        for row in (
            pr(mergeable='MERGEABLE', status='CLEAN'),
            pr(mergeable='MERGEABLE', status='UNKNOWN'),
            pr(mergeable='UNKNOWN', status='UNKNOWN'),
            pr(mergeable='UNKNOWN', status='BLOCKED'),
        ):
            lines, mails, state = self.run_pass([row], workers=[builder()])
            self.assertEqual((lines, mails), ([], []), row['mergeable'] + '/' + row['mergeStateStatus'])
            self.assertNotIn('conflicting_pr_alert', state)

    def test_same_head_does_not_repeat_and_a_new_head_does(self):
        lines, mails, state = self.run_pass([pr()], workers=[builder()])
        self.assertEqual(len(lines), 1)
        self.assertEqual(len(mails), 1)
        again_lines, again_mails, state = self.run_pass(
            [pr()], json.loads(json.dumps(state)), workers=[builder()])
        self.assertEqual((again_lines, again_mails), ([], []))
        new_lines, new_mails, _state = self.run_pass(
            [pr(head=NEXT)], json.loads(json.dumps(state)), workers=[builder()])
        self.assertEqual(new_lines, [
            'CONFLICTING: %s #9 %s needs merge with origin/main' % (REPO, NEXT[:8]),
        ])
        self.assertEqual([terminal for terminal, _text in new_mails], ['term_builder'])

    def test_a_builder_who_appears_later_is_reminded_once(self):
        lines, mails, state = self.run_pass([pr()], workers=[])
        self.assertEqual(len(lines), 1)
        self.assertEqual(mails, [])
        later_lines, later_mails, state = self.run_pass(
            [pr()], json.loads(json.dumps(state)), workers=[builder()])
        self.assertEqual(later_lines, [])
        self.assertEqual(len(later_mails), 1)
        done_lines, done_mails, _state = self.run_pass(
            [pr()], json.loads(json.dumps(state)), workers=[builder()])
        self.assertEqual((done_lines, done_mails), ([], []))

    def test_a_failed_send_retries_the_mail_and_not_the_line(self):
        def refuse(_terminal, _text):
            return False

        lines, mails, state = self.run_pass([pr()], workers=[builder()], notify=refuse)
        self.assertEqual(len(lines), 1)
        self.assertEqual(len(mails), 1)
        retry_lines, retry_mails, state = self.run_pass(
            [pr()], json.loads(json.dumps(state)), workers=[builder()], notify=refuse)
        self.assertEqual(retry_lines, [])
        self.assertEqual(len(retry_mails), 1)
        ok_lines, ok_mails, state = self.run_pass(
            [pr()], json.loads(json.dumps(state)), workers=[builder()])
        self.assertEqual((ok_lines, [m[0] for m in ok_mails]), ([], ['term_builder']))
        quiet_lines, quiet_mails, _state = self.run_pass(
            [pr()], json.loads(json.dumps(state)), workers=[builder()])
        self.assertEqual((quiet_lines, quiet_mails), ([], []))


if __name__ == '__main__':
    unittest.main()
