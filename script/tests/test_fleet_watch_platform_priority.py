"""Owner rule 2026-12-24 (#2915): configured repo order, then Web, iOS, Android at equal priority in a project repo."""
import importlib.util
import unittest
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

DOT = 'owner/dotfiles'
ONE = 'owner/zebra'  # configured before ALPHA, so name order and configured order differ
TWO = 'owner/alpha'
REPOS = [ONE, DOT, TWO]


def row(number, title='', labels=('P1',), created='2026-01-01T00:00:00Z'):
    return {'number': number, 'title': title, 'body': '## Acceptance\n- [ ] done',
            'labels': [{'name': n} for n in ('ready-for-agent',) + tuple(labels)], 'createdAt': created}


def order(pairs, repos=REPOS, config=None):
    """Issue numbers in the order next_ready_issue would hand them out."""
    left, out = list(pairs), []
    while left:
        repo, issue = fw.next_ready_issue(repos, lambda r: [i for name, i in left if name == r], config)
        out.append(issue['number'])
        left.remove((repo, issue))
    return out


class PlatformOrder(unittest.TestCase):
    def test_web_then_ios_then_android_beats_size_age_and_number(self):
        self.assertEqual(order([
            (ONE, row(1, 'feat(android): x', ('P1', 'size:S'), '2025-01-01T00:00:00Z')),
            (ONE, row(2, 'feat(ios): x', ('P1', 'size:S'), '2025-06-01T00:00:00Z')),
            (ONE, row(3, 'feat(orders): x', ('P1', 'size:M'))),
        ]), [3, 2, 1])

    def test_higher_p_label_beats_platform(self):
        self.assertEqual(order([
            (ONE, row(1, 'feat(web): x', ('P2',))),
            (ONE, row(2, 'feat(android): x', ('P1',))),
        ]), [2, 1])

    def test_same_platform_keeps_size_then_age(self):
        self.assertEqual(order([
            (ONE, row(1, 'feat(ios): x', ('P1',))),
            (ONE, row(2, 'feat(ios): x', ('P1',), '2025-01-01T00:00:00Z')),
            (ONE, row(3, 'feat(ios): x', ('P1', 'size:S'))),
        ]), [3, 2, 1])

    def test_dotfiles_ignores_platform_words(self):
        self.assertEqual(order([(DOT, row(1, 'feat(android): lint')), (DOT, row(2, 'feat(web): lint'))]), [1, 2])

    def test_platform_detection(self):
        for want, title, labels in (
            (0, 'feat(orders): x', ()),
            (0, '', ()),
            (0, 'feat(web): Android phase 1', ()),
            (0, 'audit: checkout (Web, iOS, Android)', ()),
            (0, 'fix(biosync): webhook for androids', ()),
            (0, 'fix(ios): x', ('web',)),
            (0, 'x', ('area:web2',)),
            (1, 'feat(ios-consumer): x', ()),
            (1, 'fix: iPad layout', ()),
            (1, 'feat(mobile): Align receipts (iOS and Android)', ()),
            (1, 'fix(ios): match the web copy', ()),
            (1, 'x', ('platform:iOS',)),
            (2, 'fix(android): match iOS', ()),
            (2, 'feat(mobile): Android版 calendar', ()),
            (2, 'fix(signin): match iOS', ('area:android',)),
        ):
            with self.subTest(title=title, labels=labels):
                self.assertEqual(fw.issue_platform_rank(ONE, row(1, title, labels)), want)


class RepoOrder(unittest.TestCase):
    def test_dotfiles_then_configured_order_beats_p_label_and_platform(self):
        pairs = [(TWO, row(1, 'feat(web): x', ('P1',))), (ONE, row(2, 'feat(android): x', ('P3',))), (DOT, row(3, 'x', ('P3',)))]
        self.assertEqual(order(pairs), [3, 2, 1])
        self.assertEqual(order(pairs, [TWO, ONE, DOT]), [3, 1, 2])

    def test_p0_bug_and_red_main_in_a_later_repo_go_first(self):
        self.assertEqual(order([
            (DOT, row(1, 'x')),
            (ONE, row(2, 'x')),
            (TWO, row(3, 'feat(android): x', ('P0',))),
            (TWO, row(4, fw.MAIN_RED_TITLE_PREFIX + 'x', ('P2',))),
        ]), [4, 3, 1, 2])

    def test_queue_group_goes_before_repo_order(self):
        config = {'work_order': {'queue_groups': [{'repo': TWO}, {'name': 'rest'}]}}
        self.assertEqual(order([(ONE, row(1)), (DOT, row(2)), (TWO, row(3))], config=config), [3, 2, 1])

    def test_unlisted_repo_goes_last(self):
        ranks = [fw.issue_repo_rank(repo, REPOS) for repo in (DOT, ONE, TWO, 'owner/other')]
        self.assertEqual(ranks, sorted(set(ranks)))


class ScanPassOrder(unittest.TestCase):
    def test_issue_scan_pass_starts_web_ios_android(self):
        import test_fleet_watch_2260 as scan_fixture
        issues = [scan_fixture.row(n, body=scan_fixture.FULL, title=title)
                  for n, title in ((1, 'feat(android): x'), (2, 'feat(ios): x'), (3, 'feat(orders): x'))]
        _s, _n, bits, _starts = scan_fixture.scan(issues, lint=[])
        self.assertEqual([b for b in bits if b.startswith('issue_start=')], ['issue_start=3', 'issue_start=2', 'issue_start=1'])


if __name__ == '__main__':
    unittest.main()
