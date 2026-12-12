"""#2434: an open tracking epic with no live worker and no open PR on it or a slice gets a digest line."""
import importlib.util
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402

spec = importlib.util.spec_from_file_location('fleet_watch_2434', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

NOW = 1_700_000_000.0
IDLE = ['tracking epic o/proj#90 has no active slice; audit remaining slices or close']
CONFIG = {'issue_scan': {'repos': ['o/proj'], 'repo_roots': {'o/proj': '/x/proj', 'o/other': '/x/other'}}}


def issue(number, *labels, body=''):
    return {'number': number, 'body': body, 'labels': [{'name': x} for x in labels]}


def pr(title='t', body='', branch='x'):
    return {'title': title, 'body': body, 'headRefName': branch}


def worker(root, number=90):
    return {'state': 'ready', '_task_title': '#%d|fullstack-dev' % number, 'workspace': 'id::%s/wt' % root}


EPIC = issue(90, 'tracking')


class TrackingEpicTest(unittest.TestCase):
    def run_pass(self, issues=(EPIC,), prs=(), workers=(), state=None, now=NOW):
        rows = lambda value: lambda _repo: None if value is None else list(value)
        return fw.tracking_epic_pass(CONFIG, {} if state is None else state, now, list(workers),
                                     list_issues=rows(issues), list_prs=rows(prs))

    def test_idle_epic_is_listed_once_per_six_hours(self):
        state = {}
        self.assertEqual(self.run_pass(state=state), IDLE)
        self.assertEqual(self.run_pass(state=state, now=NOW + 60), [])
        self.assertEqual(self.run_pass(state=state, now=NOW + fw.TRACKING_CHECK_SECONDS), IDLE)

    def test_deferred_or_blocked_epic_is_quiet(self):
        for label in ('deferred', 'blocked'):
            self.assertEqual(self.run_pass(issues=[issue(90, 'tracking', label)]), [])

    def test_open_pr_on_epic_or_slice_keeps_it_quiet(self):
        for row in (pr(title='x (#90)'), pr(body='Refs #90'), pr(body='Refs o/proj#90'),
                    pr(body='Closes O/Proj#90'), pr(branch='me/issue-90')):
            self.assertEqual(self.run_pass(prs=[row]), [], row)
        for body in ('Parent: #90', 'Part of o/proj#90.'):
            self.assertEqual(self.run_pass(issues=[EPIC, issue(41, body=body)], prs=[pr(branch='me/issue-41')]), [], body)

    def test_another_repos_pr_reference_does_not_count(self):
        for row in (pr(body='Refs other/repo#90'), pr(title='port of other/repo#90'),
                    pr(body='https://github.com/other/repo#90')):
            self.assertEqual(self.run_pass(prs=[row]), IDLE, row)

    def test_issue_naming_another_repos_epic_is_not_a_slice(self):
        child = issue(41, body='Parent: other/repo#90')
        self.assertEqual(self.run_pass(issues=[EPIC, child], prs=[pr(branch='me/issue-41')]), IDLE)

    def test_longer_number_is_not_the_epic(self):
        self.assertEqual(self.run_pass(prs=[pr(body='Closes #900')]), IDLE)

    def test_live_workers_count_by_repo(self):
        self.assertEqual(self.run_pass(workers=[worker('/x/other')]), IDLE)
        self.assertEqual(self.run_pass(workers=[worker('/x/proj')]), [])
        self.assertEqual(self.run_pass(workers=[worker('/x/unknown')]), [], 'unknown repo counts')

    def test_unreadable_list_is_not_flagged_and_not_marked_checked(self):
        for lists in ({'issues': None}, {'prs': None}):
            state = {}
            self.assertEqual(self.run_pass(state=state, **lists), [])
            self.assertEqual(state['tracking_epic_checked'], {})
            self.assertEqual(self.run_pass(state=state, now=NOW + 60), IDLE)

    def test_list_at_its_limit_is_unreadable_not_complete(self):
        for fetch in (fw.fetch_open_issue_rows, fw.fetch_tracking_prs):
            for count, complete in ((999, True), (1000, False)):
                def run(command, **_kwargs):
                    self.assertEqual(command[command.index('--limit') + 1], '1000')
                    return SimpleNamespace(stdout=json.dumps([{}] * count))

                self.assertEqual(fetch('o/proj', run=run) is not None, complete, (fetch, count))

    def test_pr_fetch_asks_for_every_field_the_rule_reads(self):
        seen = []

        def run(command, **_kwargs):
            seen.extend(command[command.index('--json') + 1].split(','))
            return SimpleNamespace(stdout='[]')

        fw.fetch_tracking_prs('o/proj', run=run)
        self.assertEqual({'title', 'body', 'headRefName'} - set(seen), set())


if __name__ == '__main__':
    unittest.main()
