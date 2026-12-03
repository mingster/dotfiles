"""#2346: fleet-watch mirrors ship.sh's per role FAIL coverage and retries ship.sh when the PR body or a Countersign changes."""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_2346', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1730 import BIG_CODE, NOW, PICK, REPO, TEST_FILES, pr, scan_config  # noqa: E402

OLD = 'e' * 40


def verdict(result, head, role='', **extra):
    line = 'Verdict: %s head=%s verifier=ctx_v author=ctx_a agent=cursor model=m' % (result, head)
    return dict({'body': line + (' role=%s' % role if role else '')}, **extra)


def row(*verdicts, files=BIG_CODE):
    out = pr(1, files)
    out['comments'] += list(verdicts)
    return out


def babysit(pr_row, state=None):
    starts = []
    with tempfile.TemporaryDirectory() as root:
        notices, lines, _bits = fw.babysit_pass(
            scan_config(root), {} if state is None else state, [], pr_fetch=lambda _r: [pr_row],
            start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0))[1],
            pick=PICK, owner_check=lambda _pr, **_kw: None,
        )
    return starts, notices, lines


class PerRoleFail(unittest.TestCase):
    def test_untagged_fail_at_an_older_head_still_gets_a_verifier_after_a_secops_pass(self):
        pr_row = row()
        head = pr_row['headRefOid']
        pr_row['comments'] += [verdict('FAIL', OLD), verdict('PASS', head, 'secops-finops')]
        starts, _n, lines = babysit(pr_row)
        self.assertEqual(len(starts), 1, lines)

    def test_an_edited_untagged_pass_does_not_cover_the_older_fail(self):
        pr_row = row()
        head = pr_row['headRefOid']
        pr_row['comments'] += [verdict('FAIL', OLD), verdict('PASS', OLD, includesCreatedEdit=True),
                               verdict('PASS', head, 'secops-finops')]
        starts, _n, lines = babysit(pr_row)
        self.assertEqual(len(starts), 1, lines)

    def test_a_covered_untagged_fail_starts_nothing(self):
        pr_row = row()
        head = pr_row['headRefOid']
        pr_row['comments'] += [verdict('FAIL', OLD), verdict('PASS', OLD), verdict('PASS', head, 'secops-finops')]
        starts, _n, lines = babysit(pr_row)
        self.assertEqual(starts, [], lines)

    def test_an_untagged_verdict_at_the_head_starts_nothing(self):
        pr_row = row()
        pr_row['comments'] += [verdict('FAIL', OLD), verdict('PASS', pr_row['headRefOid'])]
        starts, _n, lines = babysit(pr_row)
        self.assertEqual(starts, [], lines)

    def test_a_size_zero_pr_with_an_uncovered_fail_gets_a_verifier_without_waiting_for_ship(self):
        pr_row = row(files=TEST_FILES)
        pr_row['comments'] += [verdict('FAIL', OLD), verdict('PASS', pr_row['headRefOid'], 'secops-finops')]
        starts, _n, lines = babysit(pr_row)
        self.assertEqual(len(starts), 1, lines)

    def test_an_uncovered_tagged_fail_is_reported_once_per_head(self):
        pr_row = row()
        pr_row['comments'] += [verdict('FAIL', OLD, 'secops-finops'), verdict('PASS', pr_row['headRefOid'])]
        state = {}
        starts, notices, _l = babysit(pr_row, state)
        self.assertEqual(starts, [])
        self.assertEqual(len([n for n in notices if 'secops-finops' in str(n)]), 1, notices)
        _s, notices, _l = babysit(pr_row, state)
        self.assertFalse([n for n in notices if 'secops-finops' in str(n)], notices)


class AssignedHead(unittest.TestCase):
    def test_a_standing_verifier_is_free_once_its_head_has_a_verdict_even_after_a_later_fail(self):
        pr_row = row()
        assigned = pr_row['headRefOid']
        pr_row['comments'] += [verdict('PASS', assigned), verdict('FAIL', OLD)]
        rec = {'repo': REPO, 'current_pr': 1, 'current_head': assigned}
        self.assertTrue(fw.standing_idle(rec, {(REPO, 1): pr_row}))


def scan(pr_row, state, rc=1):
    starts = []
    notices, bits = fw.issue_scan_pass(
        scan_config('/tmp/app'), state, NOW, [], list_issues=lambda _r: [], pr_fetch=lambda _r: [pr_row],
        gate_check=lambda _c: True, admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
        start_worker=lambda cmd: (starts.append(cmd), rc)[1],
    )
    return starts


class ShipRetry(unittest.TestCase):
    def setUp(self):
        self.row = pr(1, TEST_FILES)  # tier 0: ready on Review PASS, so the ship start is the only moving part
        self.state = {'issue_scan_backlog_sweep_at': NOW}
        self.assertEqual(len(scan(self.row, self.state)), 1)

    def test_an_unchanged_pr_is_not_shipped_again(self):
        self.assertEqual(scan(self.row, self.state), [])

    def test_an_unrelated_comment_does_not_retry(self):
        self.row['comments'].append({'body': 'thanks'})
        self.row['updatedAt'] = '2026-01-02T00:00:00Z'
        self.assertEqual(scan(self.row, self.state), [])

    def test_a_body_edit_retries_once(self):
        self.row['body'] += '\n## Readers\nnone'
        self.assertEqual(len(scan(self.row, self.state)), 1)
        self.assertEqual(scan(self.row, self.state), [])

    def test_a_countersign_comment_retries_once(self):
        self.row['comments'].append({'body': 'Countersign: Elon head=%s reason=ok' % self.row['headRefOid']})
        self.assertEqual(len(scan(self.row, self.state)), 1)
        self.assertEqual(scan(self.row, self.state), [])

    def test_a_head_recorded_before_this_change_is_adopted_then_retries_on_change(self):
        self.state['issue_scan_ship'][REPO][self.row['headRefOid']] = True
        self.assertEqual(scan(self.row, self.state), [])
        self.row['body'] += '\nmore'
        self.assertEqual(len(scan(self.row, self.state)), 1)


if __name__ == '__main__':
    unittest.main()
