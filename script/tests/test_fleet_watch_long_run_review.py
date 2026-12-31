#!/usr/bin/env python3
"""One postmortem notice and one JSONL record per worker run over 40 minutes (#3419)."""
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: E402

SCRIPT = Path(__file__).resolve().parent.parent / 'fleet-watch.py'


def load_fleet_watch():
    spec = importlib.util.spec_from_file_location('fleet_watch_long_run_review', SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


fw = load_fleet_watch()

NOW = 1_800_000_000.0
REPO = 'o/r'


def worker(did='ctx_a', title='#5|fullstack-dev', **extra):
    return dict({'dispatchId': did, '_task_title': title, '_repo': REPO, 'state': 'running',
                 'agent': 'claude/claude-opus-5-6'}, **extra)


def receipt(result, head):
    return {'body': 'Checks: %s head=%s\ndetail' % (result, head * 40), 'createdAt': '2027-01-01T00:00:00Z'}


def pull(number=12, body='Closes #5', comments=()):
    return {'number': number, 'state': 'OPEN', 'body': body, 'headRefName': 'work', 'comments': list(comments)}


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.path = self.dir / 'state' / 'long-run-reviews.jsonl'
        self.state = {}

    def review(self, row, minutes=41, prs=(), now=NOW, config=None, ended=None):
        started = {'started': (now if ended is None else ended) - minutes * 60}
        if ended is not None:
            started['ended'] = ended
        return fw.long_run_review_pass(
            self.state, now, [row], {REPO: list(prs)}, config=config,
            started_rows={row['dispatchId']: started}, path=self.path)

    def records(self):
        return [json.loads(line) for line in self.path.read_text().splitlines()] if self.path.exists() else []


class Trigger(Base):
    def test_over_threshold_emits_one_line_and_one_record(self):
        self.state['ask_wait_seconds'] = {'ctx_a': 300}
        self.state['open_asks'] = {
            'm1': {'at': NOW - 900, 'dispatch': 'ctx_a', 'answered': True, 'answered_at': NOW - 600},
            'm2': {'at': NOW - 120, 'dispatch': 'ctx_a'},
            'm3': {'at': NOW - 6000, 'dispatch': 'ctx_other'},
        }
        prs = [pull(11, body='Closes #55', comments=[receipt('FAIL', 'f')]),
               pull(comments=[receipt('FAIL', 'a'), receipt('FAIL', 'b'), receipt('PASS', 'c'), {'body': 'Checks: FAIL soon'}])]
        lines = self.review(worker(), prs=prs)
        self.assertEqual(len(lines), 1)
        self.assertNotIsInstance(lines[0], fw.Urgent)
        for part in ('long-run-review: ctx_a', 'o/r#5', 'fullstack-dev', '41 min', 'checks_fail=2', 'ask_wait=12 min', 'worker-read'):
            self.assertIn(part, lines[0])
        self.assertEqual(self.records(), [{
            'ts': fw.utc_stamp(NOW), 'dispatchId': 'ctx_a', 'role': 'fullstack-dev', 'repo': REPO, 'target': '#5',
            'elapsed_min': 41, 'host': 'local', 'model': 'claude-opus-5-6', 'checks_fail_count': 2, 'open_ask_wait_min': 12}])

    def test_second_pass_adds_nothing(self):
        self.assertEqual(len(self.review(worker())), 1)
        self.assertEqual(self.review(worker(), minutes=46, now=NOW + 300), [])
        self.assertEqual(len(self.records()), 1)

    def test_pass_killed_before_state_save_repeats_the_line_not_the_record(self):
        self.review(worker())
        self.state = {}
        self.assertEqual(len(self.review(worker())), 1)
        self.assertEqual(len(self.records()), 1)

    def test_recently_finished_worker_is_reviewed_and_an_old_one_is_not(self):
        done = worker(state='released')
        self.assertEqual(len(self.review(done, minutes=45, ended=NOW - 60)), 1)
        self.assertEqual(self.records()[0]['elapsed_min'], 45)
        old = worker('ctx_old', state='released')
        self.assertEqual(self.review(old, minutes=45, ended=NOW - 2 * 3600), [])

    def test_no_matching_pr_is_not_reported_as_zero_failures(self):
        self.assertIn('checks_fail=n/a', self.review(worker())[0])
        self.assertIsNone(self.records()[0]['checks_fail_count'])

    def test_unwritable_log_still_emits_the_line(self):
        self.path.parent.write_text('a file where the folder should be')
        self.assertEqual(len(self.review(worker())), 1)

    def test_threshold_comes_from_config(self):
        self.assertEqual(self.review(worker(), minutes=41, config={'long_run_review_min': 60}), [])
        self.assertEqual(len(self.review(worker(), minutes=61, config={'long_run_review_min': 60})), 1)


class FinishedEarly(Base):
    """A finished worker whose terminal stays open is judged by its own run time (#3434)."""

    def passes(self, *ticks):
        """Run the duration pass then the review pass, as main() does, for each (minute, row)."""
        log, lines = self.dir / 'durations.jsonl', []
        for minute, row in ticks:
            now = NOW + minute * 60
            fw.worker_duration_pass({}, self.state, now, [row], [], repo_of=lambda w: REPO,
                                    labels_of=lambda repo, number: ['size:S'], log_path=log)
            lines += fw.long_run_review_pass(self.state, now, [row], {}, path=self.path,
                                             started_rows=fw.worker_durations().read(log))
        return lines

    def test_done_hold_with_the_terminal_open_50_minutes_is_not_flagged(self):
        self.assertEqual(self.passes((0, worker())), [])
        self.state['done_hold'] = {'ctx_a': {'since': NOW + 5 * 60}}
        self.assertEqual(self.passes((50, worker()), (55, worker(state='released'))), [])
        self.assertEqual(self.records(), [])

    def test_done_hold_is_not_flagged_when_the_duration_pass_was_skipped(self):
        self.state['done_hold'] = {'ctx_a': {'since': NOW - 45 * 60}}
        self.assertEqual(self.review(worker(), minutes=50), [])

    def test_late_logged_end_is_corrected_by_the_task_completion_time(self):
        row = worker(state='completed', _task_completed_at=fw.utc_stamp(NOW - 45 * 60))
        self.assertEqual(self.review(row, minutes=50, ended=NOW), [])

    def test_running_50_minutes_is_flagged(self):
        self.assertEqual(len(self.passes((0, worker()), (50, worker()))), 1)
        self.assertEqual(self.records()[0]['elapsed_min'], 50)

    def test_50_minute_run_noticed_over_an_hour_after_it_ended_is_flagged(self):
        done = worker(state='completed', _task_completed_at=fw.utc_stamp(NOW + 50 * 60))
        self.assertEqual(len(self.passes((0, worker()), (120, done))), 1)
        self.assertEqual(self.records()[0]['elapsed_min'], 50)


class NoTrigger(Base):
    def test_39_minutes_does_not_trigger(self):
        self.assertEqual(self.review(worker(), minutes=39), [])
        self.assertEqual(self.records(), [])

    def test_release_deploy_and_regression_lanes_do_not_trigger(self):
        for title in ('#5|release-manager', 'release-manager - ship main', 'deploy-staging abc123', 'deploy-prod abc123',
                      'regression-staging', '#5|qa-sdet|regression-s1'):
            with self.subTest(title=title):
                self.assertEqual(self.review(worker(title=title), minutes=200), [])
        self.assertEqual(self.records(), [])

    def test_worker_without_a_start_time_does_not_trigger(self):
        self.assertEqual(fw.long_run_review_pass(self.state, NOW, [worker()], {}, started_rows={}, path=self.path), [])


class AskWait(Base):
    def test_wait_stops_at_the_answer_and_survives_the_worker_ending(self):
        row = worker(terminal='term_w')
        ask = {'id': 'm1', 'type': 'question', 'from': 'term_w', 'payload': {'dispatchId': 'ctx_a'}}
        reply = {'id': 'm2', 'type': 'status', 'to': 'term_w', 'payload': {'dispatchId': 'ctx_a'}}
        fw.unanswered_ask_notices(self.state, NOW, [ask], [row])
        fw.unanswered_ask_notices(self.state, NOW + 600, [ask, reply], [row])
        fw.unanswered_ask_notices(self.state, NOW + 1800, [ask, reply], [row])
        self.assertEqual(fw.ask_wait_seconds(self.state, 'ctx_a', NOW + 1800), 600)
        fw.unanswered_ask_notices(self.state, NOW + 2400, [ask, reply], [dict(row, state='released')])
        self.assertEqual(self.state['open_asks'], {})
        self.assertEqual(fw.ask_wait_seconds(self.state, 'ctx_a', NOW + 2400), 600)


class MainLoop(Base):
    def test_a_real_pass_queues_the_line_and_writes_the_record(self):
        fleet_watch_test_env.guard_gh_writes(self)
        config, state = self.dir / 'config.json', self.dir / 'state.json'
        config.write_text(json.dumps({'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                                      'babysit': {'repos': [REPO], 'repo_roots': {REPO: '/w/r'}}}))
        with fleet_watch_test_env.isolated_main_env(self.dir):
            fw = load_fleet_watch()  # default paths are fixed at import: under the real HOME a pass drains real files
            fw.worker_durations().append({'event': 'start', 'dispatch': 'ctx_a', 'at': fw.time.time() - 41 * 60})
            with patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                    patch.object(fw, 'rpc', return_value={'workers': [], 'terminals': [], 'messages': [], 'tasks': [], 'worktrees': []}), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1, '', '')), \
                    patch.object(fw.subprocess, 'Popen', side_effect=OSError('no child process in tests')), \
                    patch.object(fw, 'read_orca_inventory', return_value={'messages': [], 'workers': [worker(workspace='id::/w/r/issue-5')], 'alive': {'r': True}, 'leads': {}}), \
                    patch.object(fw, 'fetch_open_prs', return_value=[pull(comments=[receipt('FAIL', 'a')])]), \
                    patch.object(fw, 'fetch_prs', return_value=[]), \
                    patch.object(fw, 'worker_size', return_value='S'), \
                    patch.object(fw, 'deliver_notices') as deliver:
                self.assertEqual(fw.main(), 0)
        lines = [str(n) for n in deliver.call_args.args[2] if 'long-run-review:' in str(n)]
        self.assertEqual(len(lines), 1, deliver.call_args.args[2])
        written = self.dir / '.local/state/agent-team/long-run-reviews.jsonl'
        self.assertEqual([(r['dispatchId'], r['repo'], r['checks_fail_count']) for r in map(json.loads, written.read_text().splitlines())],
                         [('ctx_a', REPO, 1)])
        self.assertIn('ctx_a', json.loads(state.read_text())['long_run_reviewed'])


if __name__ == '__main__':
    unittest.main()
