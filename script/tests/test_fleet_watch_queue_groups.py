"""Owner rule 2026-12-13 (#2500): work_order.queue_groups sets the issue_scan queue order."""
import importlib.util
import unittest
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

APP = 'owner/app'
DOT = 'owner/dotfiles'
CONFIG = {'work_order': {'queue_groups': [
    {'name': 'dotfiles', 'repo': DOT},
    {'name': 'rsvp-ios', 'repo': APP, 'title_words': ['rsvp', 'ios']},
    {'name': 'rest'},
]}}


def row(number, title, labels=('P1',), created='2026-01-01T00:00:00Z'):
    labels = ('ready-for-agent', 'size:M') + tuple(labels)
    return {'number': number, 'title': title, 'body': '## Acceptance\n- [ ] done',
            'labels': [{'name': n} for n in labels], 'createdAt': created}


def order(pairs, config=CONFIG):
    return [p[1]['number'] for p in sorted(pairs, key=lambda pair: fw.issue_scan_queue_key(*pair, config))]


class QueueGroups(unittest.TestCase):
    def test_four_p1_same_age_follow_groups(self):
        pairs = [
            (APP, row(4, 'feat(inventory): w')),
            (APP, row(3, 'feat(ios): y')),
            (APP, row(2, 'fix(rsvp): x')),
            (DOT, row(1, 'fix(fleet-watch): z')),
        ]
        self.assertEqual(order(pairs), [1, 2, 3, 4])

    def test_priority_beats_group_while_group_breaks_same_p_ties(self):
        pairs = [
            (APP, row(1, 'feat(inventory): w', ('P1',))),
            (APP, row(2, 'rsvp(ios): month', ('P2',))),
            (DOT, row(3, 'docs: x', ('P2',))),
            (DOT, row(4, 'chore: low', ('P3',))),
        ]
        self.assertEqual(order(pairs), [1, 3, 2, 4])

    def test_p0_and_main_red_beat_every_group(self):
        red = row(9, fw.MAIN_RED_TITLE_PREFIX + ' x', ('P2',))
        pairs = [
            (DOT, row(1, 'fix(fleet-watch): z', ('P1',))),
            (APP, row(2, 'feat(inventory): w', ('P0',))),
            (APP, red),
        ]
        self.assertEqual(order(pairs), [9, 2, 1])

    def test_word_boundary_and_any_case(self):
        group = lambda title: fw.issue_queue_group(APP, {'title': title}, CONFIG)
        self.assertEqual(group('fix(biosync): x'), 2)
        self.assertEqual(group('rsvps: plural'), 2)
        self.assertEqual(group('RSVP iOS: tile tint'), 1)
        self.assertEqual(group('ios(store-clerk): z'), 1)
        # title_words with a repo only match that repo
        self.assertEqual(fw.issue_queue_group('owner/other', {'title': 'fix(rsvp): x'}, CONFIG), 2)

    def test_next_ready_issue_uses_same_key(self):
        listed = {
            APP: [row(1, 'feat(inventory): w'), row(2, 'fix(rsvp): x')],
        }
        repo, issue = fw.next_ready_issue(list(listed), listed.get, CONFIG)
        self.assertEqual((repo, issue['number']), (APP, 2))
        listed[DOT] = [row(3, 'fix(fleet-watch): z', ('P2',))]
        repo, issue = fw.next_ready_issue(list(listed), listed.get, CONFIG)
        self.assertEqual((repo, issue['number']), (APP, 2))
        listed[DOT].append(row(4, 'fix(fleet-watch): p1', ('P1',)))
        repo, issue = fw.next_ready_issue(list(listed), listed.get, CONFIG)
        self.assertEqual((repo, issue['number']), (DOT, 4))

    def test_absent_or_malformed_groups_keep_priority_first_with_dotfiles_same_p_tiebreaker(self):
        same_p = [(APP, row(2, 'fix(rsvp): x')), (APP, row(1, 'feat(inventory): w')), (DOT, row(3, 'z', ('P1',)))]
        lower_dot = [(APP, row(2, 'fix(rsvp): x', ('P1',))), (DOT, row(3, 'z', ('P3',)))]
        for config in (None, {}, {'work_order': {}}, {'work_order': {'queue_groups': []}},
                       {'work_order': {'queue_groups': 'dotfiles'}}, {'work_order': 'x'}):
            self.assertEqual(order(same_p, config), [3, 1, 2], config)
            self.assertEqual(order(lower_dot, config), [2, 3], config)

    def test_malformed_entries_never_match(self):
        config = {'work_order': {'queue_groups': [
            'dotfiles', {'repo': 7}, {'title_words': 'rsvp'}, {'title_words': [None, '']}, {'repo': ''}, {'repo': None}, {'title_words': None},
            {'name': 'rsvp', 'title_words': ['rsvp']},
        ]}}
        self.assertEqual(fw.issue_queue_group(DOT, {'title': 'fix(rsvp): x'}, config), 7)
        self.assertEqual(fw.issue_queue_group(DOT, {'title': 'docs'}, config), 8)
        self.assertEqual(fw.issue_queue_group(DOT, {}, CONFIG), 0)

    def test_bare_repo_name_matches_name_only(self):
        config = {'work_order': {'queue_groups': [{'repo': 'dotfiles'}, {}]}}
        self.assertEqual(fw.issue_queue_group(DOT, {}, config), 0)
        self.assertEqual(fw.issue_queue_group('owner/my-dotfiles', {}, config), 1)


class ScanPassOrder(unittest.TestCase):
    def test_issue_scan_pass_starts_in_group_order(self):
        import test_fleet_watch_2260 as scan_fixture
        config = scan_fixture.scan_config('/work/app')
        config['work_order'] = {'queue_groups': [{'name': 'rsvp-ios', 'title_words': ['rsvp', 'ios']}, {'name': 'rest'}]}
        issues = [scan_fixture.row(1, body=scan_fixture.FULL, title='feat(inventory): w'),
                  scan_fixture.row(2, body=scan_fixture.FULL, title='fix(rsvp): x')]
        _s, _n, bits, starts = scan_fixture.scan(issues, lint=[], config=config)
        self.assertEqual([b for b in bits if b.startswith('issue_start=')], ['issue_start=2', 'issue_start=1'])
        self.assertEqual(len(starts), 2)
        _s, _n, bits, _st = scan_fixture.scan(issues, lint=[])
        self.assertEqual([b for b in bits if b.startswith('issue_start=')], ['issue_start=1', 'issue_start=2'])


if __name__ == '__main__':
    unittest.main()
