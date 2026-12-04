"""#1730: fleet-watch tiers. Tier 0 ships on Review PASS plus green Checks with no verifier.
Tier 1 verifiers start first and sit outside the per pass cap. Tier 2 is unchanged."""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

REPO = 'o/r'
NOW = 1_700_000_000.0
PICK = lambda _role, **_kw: {'selected': {'provider': 'cursor', 'model': 'm', 'eligible': True}}  # noqa: E731
TEST_FILES = [{'path': 'script/tests/test_x.py', 'additions': 20, 'deletions': 0}]
SMALL_CODE = [{'path': 'script/x.py', 'additions': 10, 'deletions': 5}]
BIG_CODE = [{'path': 'script/x.py', 'additions': 300, 'deletions': 5}]
UI_CODE = [{'path': 'web/Button.tsx', 'additions': 3, 'deletions': 1}]


def pr(number, files, review=True, verdict=False, head=None):
    head = head or ('%x' % number) * 40
    head = head[:40]
    comments = []
    if review:
        comments.append({'body': 'Review: PASS head=%s model=opus' % head})
    if verdict:
        comments.append({'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % head})
    return {
        'number': number, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head, 'headRefName': 'b%d' % number,
        'statusCheckRollup': [{'name': 'checks', 'conclusion': 'SUCCESS', 'status': 'COMPLETED'}],
        'comments': comments, 'labels': [], 'mergeable': 'MERGEABLE', 'files': files,
        'body': '## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=sonnet',
    }


class Classify(unittest.TestCase):
    def test_tier_0_with_review_pass_is_ready_without_a_verdict(self):
        self.assertEqual(fw.classify_open_pr(pr(1, TEST_FILES)), 'ready')

    def test_tier_0_without_review_pass_waits(self):
        self.assertEqual(fw.classify_open_pr(pr(1, TEST_FILES, review=False)), 'waiting')

    def test_tier_2_with_review_pass_but_no_verdict_still_waits(self):
        self.assertEqual(fw.classify_open_pr(pr(1, BIG_CODE)), 'waiting')
        self.assertEqual(fw.classify_open_pr(pr(1, SMALL_CODE)), 'waiting')

    def test_a_tier_0_pr_with_red_checks_is_not_ready(self):
        row = pr(1, TEST_FILES)
        row['statusCheckRollup'] = [{'name': 'checks', 'conclusion': 'FAILURE', 'status': 'COMPLETED'}]
        self.assertNotEqual(fw.classify_open_pr(row), 'ready')

    def test_a_pr_row_without_files_is_tier_2(self):
        row = pr(1, None)
        row.pop('files')
        self.assertEqual(fw.pr_tier(row), 2)
        self.assertEqual(fw.classify_open_pr(row), 'waiting')


def scan_config(root):
    return {
        'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'run_x', 'from_terminal': 'term', 'host': 'local',
                       'agent': 'cursor', 'model': 'm', 'repo_roots': {REPO: root}},
        'host_caps': {'local': 4},
        'babysit': {'repos': [REPO], 'startup': '/bin/true', 'per_pass_cap': 2},
    }


class AutoShip(unittest.TestCase):
    def scan(self, rows, state):
        starts = []
        _n, log = fw.issue_scan_pass(
            scan_config('/tmp/app'), state, NOW, [], list_issues=lambda _r: [], pr_fetch=lambda _r: rows,
            gate_check=lambda _c: True, admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
        )
        return starts, log

    def test_tier_0_ships_at_once_on_review_pass(self):
        row = pr(1, TEST_FILES)
        starts, log = self.scan([row], {'issue_scan_backlog_sweep_at': NOW})
        self.assertIn('ship_start=%s' % row['headRefOid'][:8], log)
        self.assertEqual(len(starts), 1)

    def test_tier_2_without_a_verdict_does_not_ship(self):
        starts, log = self.scan([pr(2, BIG_CODE)], {'issue_scan_backlog_sweep_at': NOW})
        self.assertEqual(starts, [])
        self.assertFalse([b for b in log if b.startswith('ship_start')])


class Babysit(unittest.TestCase):
    def run_pass(self, rows, state=None, cap=2, dry_run=False):
        starts = []
        with tempfile.TemporaryDirectory() as root:
            config = scan_config(root)
            config['babysit']['per_pass_cap'] = cap
            _n, lines, _log = fw.babysit_pass(
                config, {} if state is None else state, [], pr_fetch=lambda _r: rows,
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0))[1],
                pick=PICK, owner_check=lambda _pr, **_kw: None, dry_run=dry_run,
            )
        return starts, lines

    def verifier_prs(self, lines):
        return [int(l.split('#')[1].split()[0]) for l in lines if ' action=verifier' in l]

    def test_tier_0_with_review_pass_starts_no_verifier(self):
        starts, lines = self.run_pass([pr(1, TEST_FILES)])
        self.assertEqual(starts, [], lines)
        self.assertTrue(any('tier0-ship' in l for l in lines), lines)

    def test_tier_0_falls_back_to_a_verifier_once_the_auto_ship_tried_this_head(self):
        row = pr(1, TEST_FILES)
        state = {'issue_scan_ship': {REPO: {row['headRefOid']: True}}}
        starts, lines = self.run_pass([row], state=state)
        self.assertEqual(len(starts), 1, lines)

    def test_tier_0_gets_a_verifier_when_fleet_watch_does_not_auto_ship_the_repo(self):
        row = pr(1, TEST_FILES)
        starts = []
        with tempfile.TemporaryDirectory() as root:
            config = scan_config(root)
            config['issue_scan']['enabled'] = False
            fw.babysit_pass(
                config, {}, [], pr_fetch=lambda _r: [row],
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0))[1],
                pick=PICK, owner_check=lambda _pr, **_kw: None,
            )
        self.assertEqual(len(starts), 1)

    def test_tier_0_without_review_pass_is_not_special(self):
        starts, _lines = self.run_pass([pr(1, TEST_FILES, review=False)])
        self.assertEqual(starts, [])  # the review gate holds it exactly as before

    def test_tier_1_verifier_does_not_count_against_the_cap(self):
        rows = [pr(1, SMALL_CODE), pr(2, SMALL_CODE), pr(3, SMALL_CODE), pr(4, BIG_CODE), pr(5, BIG_CODE)]
        starts, lines = self.run_pass(rows, cap=2)
        self.assertEqual(self.verifier_prs(lines), [1, 2, 3, 4, 5], lines)
        self.assertEqual(len(starts), 5)

    def test_tier_1_does_not_use_up_the_cap_for_tier_2(self):
        rows = [pr(1, SMALL_CODE), pr(2, SMALL_CODE), pr(3, BIG_CODE), pr(4, BIG_CODE), pr(5, BIG_CODE)]
        _starts, lines = self.run_pass(rows, cap=2, dry_run=True)
        self.assertEqual(self.verifier_prs(lines), [1, 2, 3, 4], lines)
        self.assertTrue(any('#5 ' in l and 'cap' in l for l in lines), lines)

    def test_tier_1_starts_before_a_lower_numbered_tier_2(self):
        rows = [pr(1, BIG_CODE), pr(2, BIG_CODE), pr(3, SMALL_CODE)]
        _starts, lines = self.run_pass(rows, cap=1, dry_run=True)
        self.assertEqual(self.verifier_prs(lines), [3, 1], lines)

    def test_ui_file_is_tier_2_and_counts_against_the_cap(self):
        rows = [pr(1, UI_CODE), pr(2, UI_CODE), pr(3, UI_CODE)]
        _starts, lines = self.run_pass(rows, cap=2, dry_run=True)
        self.assertEqual(self.verifier_prs(lines), [1, 2], lines)

    def test_tier_2_is_unchanged(self):
        rows = [pr(1, BIG_CODE), pr(2, BIG_CODE), pr(3, BIG_CODE)]
        starts, lines = self.run_pass(rows, cap=2)
        self.assertEqual(self.verifier_prs(lines), [1, 2], lines)
        self.assertEqual(len(starts), 2)
        self.assertTrue(any('#3 ' in l and 'cap' in l for l in lines), lines)


class SizeS(unittest.TestCase):
    """#2259: a PR whose closing issues are all size:S ships on a cold Review PASS and green Checks, and gets no verifier."""

    def setUp(self):
        self.labels = {}
        self._orig = fw.issue_label_names_or_none
        fw.issue_label_names_or_none = lambda _repo, n: self.labels.get(n)

    def tearDown(self):
        fw.issue_label_names_or_none = self._orig

    def s_pr(self, number, body='Closes #7', review_model='opus', verdict=False):
        row = pr(number, SMALL_CODE, review=False, verdict=verdict)
        if review_model:
            row['comments'].insert(0, {'body': 'Review: PASS head=%s model=%s' % (row['headRefOid'], review_model)})
        row['body'] = body + '\n' + row['body']
        return row

    def babysit(self, rows):
        return Babysit.run_pass(self, rows)

    def test_size_s_with_cold_review_is_ready_without_a_verdict(self):
        self.labels = {7: ['size:S']}
        self.assertEqual(fw.classify_open_pr(self.s_pr(1), repo=REPO), 'ready')

    def test_size_m_l_mixed_none_and_unreadable_still_wait(self):
        self.labels = {7: ['size:S'], 8: ['P2'], 9: ['size:L']}
        for body in ('Closes #8', 'Closes #9', 'Closes #7\nCloses #8', 'No closing line', 'Closes #99'):
            self.assertEqual(fw.classify_open_pr(self.s_pr(1, body=body), repo=REPO), 'waiting', body)

    def test_size_s_with_model_none_review_waits(self):
        self.labels = {7: ['size:S']}
        self.assertEqual(fw.classify_open_pr(self.s_pr(1, review_model='none'), repo=REPO), 'waiting')

    def test_babysit_starts_no_verifier_for_size_s(self):
        self.labels = {7: ['size:S']}
        starts, lines = self.babysit([self.s_pr(1)])
        self.assertEqual(starts, [], lines)
        self.assertTrue(any('size-s' in l and 'needs-cold' not in l for l in lines), lines)

    def test_babysit_size_s_with_model_none_review_waits_for_a_cold_review(self):
        self.labels = {7: ['size:S']}
        starts, lines = self.babysit([self.s_pr(1, review_model='none')])
        self.assertEqual(starts, [], lines)
        self.assertTrue(any('size-s-needs-cold-review' in l for l in lines), lines)

    def test_babysit_size_s_falls_back_to_a_verifier_once_the_auto_ship_tried_this_head(self):
        self.labels = {7: ['size:S']}
        row = self.s_pr(1)
        starts, lines = Babysit.run_pass(self, [row], state={'issue_scan_ship': {REPO: {row['headRefOid']: True}}})
        self.assertEqual(len(starts), 1, lines)

    def test_babysit_size_s_starts_a_verifier_when_auto_ship_is_off(self):
        self.labels = {7: ['size:S']}
        orig = fw.tier0_auto_ship_on
        fw.tier0_auto_ship_on = lambda _config, _repo: False
        try:
            starts, lines = self.babysit([self.s_pr(1)])
        finally:
            fw.tier0_auto_ship_on = orig
        self.assertEqual(len(starts), 1, lines)

    def test_an_issue_labelled_both_s_and_l_is_l(self):
        self.labels = {7: ['size:S', 'size:L']}
        self.assertEqual(fw.pr_budget_size(REPO, self.s_pr(1)), 'L')
        self.assertEqual(fw.classify_open_pr(self.s_pr(1), repo=REPO), 'waiting')

    def test_babysit_still_starts_a_verifier_for_size_m_and_unreadable(self):
        self.labels = {8: ['P2']}
        for body in ('Closes #8', 'Closes #99'):
            starts, lines = self.babysit([self.s_pr(1, body=body)])
            self.assertEqual(len(starts), 1, (body, lines))


class DotfilesSizeM(unittest.TestCase):
    """A dotfiles size:M PR with no protected path ships like size:S: Review PASS and green Checks, no qa verifier.
    Protected paths, other repos, size:L and PRs with no closing issue still wait for the Verdict (ship.sh dotfiles_m_lane)."""

    DOT = 'o/dotfiles'
    SAFE = [{'path': 'script/foo.sh', 'additions': 80, 'deletions': 1}, {'path': 'docs/x.md', 'additions': 1, 'deletions': 0}]

    def setUp(self):
        self.labels = {8: ['P2'], 9: ['size:L'], 7: ['size:S']}
        self._orig = fw.issue_label_names_or_none
        fw.issue_label_names_or_none = lambda _repo, n: self.labels.get(n)

    def tearDown(self):
        fw.issue_label_names_or_none = self._orig

    def m_pr(self, files=None, body='Closes #8', review_model='opus'):
        row = pr(1, self.SAFE if files is None else files, review=False)
        row['comments'].insert(0, {'body': 'Review: PASS head=%s model=%s' % (row['headRefOid'], review_model)})
        row['body'] = body + '\n' + row['body']
        return row

    def babysit(self, row, repo):
        starts = []
        with tempfile.TemporaryDirectory() as root:
            config = scan_config(root)
            config['issue_scan']['repos'] = [repo]
            config['issue_scan']['repo_roots'] = {repo: root}
            config['babysit']['repos'] = [repo]
            _n, lines, _log = fw.babysit_pass(
                config, {}, [], pr_fetch=lambda _r: [row],
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0))[1],
                pick=PICK, owner_check=lambda _pr, **_kw: None,
            )
        return starts, lines

    def test_non_protected_dotfiles_size_m_is_ready_without_a_verdict(self):
        self.assertEqual(fw.classify_open_pr(self.m_pr(), repo=self.DOT), 'ready')

    def test_babysit_starts_no_verifier_for_non_protected_dotfiles_size_m(self):
        starts, lines = self.babysit(self.m_pr(), self.DOT)
        self.assertEqual(starts, [], lines)
        self.assertTrue(any('size-m-dotfiles' in l and 'needs-cold' not in l for l in lines), lines)

    def test_babysit_waits_for_a_cold_review_when_the_review_model_is_none(self):
        starts, lines = self.babysit(self.m_pr(review_model='none'), self.DOT)
        self.assertEqual(starts, [], lines)
        self.assertTrue(any('size-m-dotfiles-needs-cold-review' in l for l in lines), lines)

    def test_protected_paths_still_need_a_verdict(self):
        for path in ('script/ship.sh', 'script/post-verdict.sh', 'script/guard-x.sh', 'script/pr-body-gate.py',
                     'script/pr-review-gates.sh', 'script/lib/pr-review-gates.sh', 'bin/owner-approve.sh',
                     '.claude/settings.json', '.claude/hooks/x.py', 'templates/agent-team/.claude/hooks/x.py',
                     'templates/agent-team/.claude/settings.json', 'templates/agent-team/docs/x.md', 'script/agent-team.sh',
                     'script/agent-hooks/guard.sh'):
            row = self.m_pr(files=self.SAFE + [{'path': path, 'additions': 1, 'deletions': 0}])
            self.assertEqual(fw.classify_open_pr(row, repo=self.DOT), 'waiting', path)
            starts, lines = self.babysit(row, self.DOT)
            self.assertEqual(len(starts), 1, (path, lines))

    def test_another_repo_size_l_and_no_closing_issue_still_need_a_verdict(self):
        self.assertEqual(fw.classify_open_pr(self.m_pr(), repo='o/app'), 'waiting')
        self.assertEqual(len(self.babysit(self.m_pr(), 'o/app')[0]), 1)
        for body in ('Closes #9', 'No closing line', 'Closes #8\nCloses #9'):
            self.assertEqual(fw.classify_open_pr(self.m_pr(body=body), repo=self.DOT), 'waiting', body)
            self.assertEqual(len(self.babysit(self.m_pr(body=body), self.DOT)[0]), 1, body)

    def test_a_cut_off_or_missing_file_list_needs_a_verdict(self):
        many = [{'path': 'script/f%d.sh' % i, 'additions': 1, 'deletions': 0} for i in range(100)]
        for files in (many, []):
            self.assertEqual(fw.classify_open_pr(self.m_pr(files=files), repo=self.DOT), 'waiting')
        row = self.m_pr()
        row.pop('files')
        self.assertEqual(fw.classify_open_pr(row, repo=self.DOT), 'waiting')


if __name__ == '__main__':
    unittest.main()
