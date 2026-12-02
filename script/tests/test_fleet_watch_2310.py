"""#2310: settle_body_lint is the one owner of "issue body fails brief-lint": the lint cache, the fix queue elon-tick
prints as W5, and the lint comment. relabel_for_lint, called only from the start path, is the one lint relabel.

One test per row of the issue's state table. Rows 13 to 18 go through the sweep."""
import hashlib
import importlib.util
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401,E402  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_2310', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import BRIEF, REPO, issue_row, scan_config  # noqa: E402

NOW = 100000.0
NO_ACCEPTANCE = BRIEF.replace('## Acceptance\n- [ ] prove it\n\n', '')
PARTS = ['Acceptance']
# Eligible to start (it has Acceptance) but the body lint stand in fails it: the start path runs (rows 8 to 10).
BAD = BRIEF.replace('## Out of scope\nother files\n\n', '')


def digest(body):
    return hashlib.sha256(body.encode('utf-8')).hexdigest()


def row(number=1, body=BRIEF, comments=(), labels=('ready-for-agent',), state=None):
    out = issue_row(number, '2026-01-02T00:00:00Z')
    out['body'] = body
    out['comments'] = [{'body': c} for c in comments]
    out['labels'] = [{'name': name} for name in labels]
    if state:
        out['state'] = state
    return out


class Gh:
    """Records every gh write; a comment exits `comment_rc`, everything else 0."""

    def __init__(self, comment_rc=0):
        self.calls = []
        self.comment_rc = comment_rc

    def __call__(self, command):
        self.calls.append(command)
        return self.comment_rc if command[:3] == ['gh', 'issue', 'comment'] else 0

    def comments(self):
        return [c for c in self.calls if c[:3] == ['gh', 'issue', 'comment']]

    def relabels(self):
        return [c for c in self.calls if c[:3] == ['gh', 'issue', 'edit'] and 'needs-triage' in c]


class Lint:
    """Stands in for lint_issue_body: returns `result` and counts calls."""

    def __init__(self, result):
        self.result = result
        self.calls = 0

    def __call__(self, _body):
        self.calls += 1
        return self.result


def scan(issues, state, body_lint, gh=None, start_lint=(), start_rc=0, fetch=None, now=NOW):
    """One real _issue_scan_pass with the body lint, the start brief lint and gh replaced."""
    gh = gh or Gh()
    starts = []
    patches = [patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'start_fits_pass', return_value=True),
               patch.object(fw, 'brief_lint_missing', return_value=list(start_lint)),
               patch.object(fw, 'lint_issue_body', body_lint)]
    for p in patches:
        p.start()
    try:
        fw.begin_pass_counts()
        _notices, bits = fw._issue_scan_pass(
            scan_config('/work/app'), state, now, [],
            pr_fetch=lambda _r: [], list_issues=lambda _r: list(issues), list_claimed=lambda _r: [],
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=lambda command: starts.append(command) or start_rc, act=gh,
            fetch_issue=fetch or (lambda _repo, _number: None),
        )
    finally:
        for p in patches:
            p.stop()
    return gh, starts, bits


def fresh_state():
    return {'issue_scan_backlog_sweep_at': NOW}


def fix(state, number=1):
    return (state.get('issue_scan_lint_fix') or {}).get(REPO, {}).get(str(number))


def cache(state, number=1):
    return (state.get('issue_scan_body_lint') or {}).get(REPO, {}).get(str(number))


def reason(state, number=1):
    return ((state.get('issue_scan_skips') or {}).get(REPO, {}).get(str(number)) or {}).get('reason')


def seeded(body, parts=PARTS, verdict='fail'):
    """State with a cached lint and a fix entry for issue 1's body."""
    state = fresh_state()
    state['issue_scan_body_lint'] = {REPO: {'1': {'hash': digest(body), 'verdict': verdict, 'parts': list(parts), 'at': NOW - 60}}}
    state['issue_scan_lint_fix'] = {REPO: {'1': {'hash': digest(body), 'parts': list(parts), 'at': NOW - 60}}}
    return state


class ReadyTime(unittest.TestCase):
    def test_row_1_clean_body_without_entry_starts(self):
        state = fresh_state()
        gh, starts, _bits = scan([row()], state, Lint(('clean', [])))
        self.assertEqual(len(starts), 1)
        self.assertIsNone(fix(state))
        self.assertEqual(gh.comments(), [])

    def test_row_2_clean_body_removes_the_entry(self):
        state = seeded(NO_ACCEPTANCE)
        scan([row()], state, Lint(('clean', [])))
        self.assertIsNone(fix(state))

    def test_row_3_same_hash_fail_does_not_lint_or_post_and_keeps_the_entry(self):
        state = seeded(NO_ACCEPTANCE)
        before = dict(fix(state))
        lint = Lint(('fail', PARTS))
        gh, _starts, _bits = scan([row(body=NO_ACCEPTANCE)], state, lint)
        self.assertEqual(lint.calls, 0)
        self.assertEqual(gh.comments(), [])
        self.assertEqual(fix(state)['hash'], before['hash'])

    def test_row_4_fail_with_comment_posted_writes_the_entry_and_never_relabels(self):
        state = fresh_state()
        gh, _starts, _bits = scan([row(body=NO_ACCEPTANCE)], state, Lint(('fail', PARTS)))
        self.assertEqual(len(gh.comments()), 1)
        first = gh.comments()[0][gh.comments()[0].index('--body') + 1].splitlines()
        self.assertEqual(first[0], 'brief-lint: issue body missing Acceptance (body %s)' % digest(NO_ACCEPTANCE)[:12])
        self.assertEqual(first[1:], ['brief-lint: missing Acceptance'])
        self.assertEqual(fix(state), {'hash': digest(NO_ACCEPTANCE), 'parts': PARTS, 'at': NOW})
        self.assertEqual(gh.relabels(), [])

    def test_row_5_comment_post_failure_holds_without_an_entry(self):
        state = fresh_state()
        gh, starts, _bits = scan([row(body=NO_ACCEPTANCE)], state, Lint(('fail', PARTS)), gh=Gh(comment_rc=1))
        self.assertIsNone(fix(state))
        self.assertEqual(reason(state), 'brief_lint_comment_failed: missing Acceptance')
        self.assertEqual(starts, [])
        self.assertEqual(gh.relabels(), [])

    def test_row_6_body_without_acceptance_still_starts_from_a_passing_comment(self):
        state = fresh_state()
        issue = row(body=NO_ACCEPTANCE, comments=['## Acceptance\n- [ ] prove it'])
        gh, starts, _bits = scan([issue], state, Lint(('fail', PARTS)))
        self.assertEqual(len(gh.comments()), 1)
        self.assertIsNotNone(fix(state))
        self.assertEqual(len(starts), 1)
        self.assertEqual(gh.relabels(), [])

    def test_row_7_tool_error_records_nothing_and_holds(self):
        state = fresh_state()
        gh, starts, _bits = scan([row(body=NO_ACCEPTANCE)], state, Lint(('tool_error', [])))
        self.assertIsNone(fix(state))
        self.assertIsNone(cache(state))
        self.assertEqual(reason(state), 'brief_lint_tool_failed')
        self.assertEqual((starts, gh.comments()), ([], []))


class StartTime(unittest.TestCase):
    def test_row_8_entry_kept_when_the_start_brief_passes_and_the_worker_starts(self):
        state = fresh_state()
        _gh, starts, _bits = scan([row(body=BAD)], state, Lint(('fail', PARTS)))
        self.assertEqual(len(starts), 1)
        self.assertIsNotNone(fix(state))

    def test_row_9_entry_kept_when_the_start_fails(self):
        state = fresh_state()
        _gh, starts, _bits = scan([row(body=BAD)], state, Lint(('fail', PARTS)), start_rc=1)
        self.assertEqual(len(starts), 1)
        self.assertIsNotNone(fix(state))

    def test_row_10_failing_start_brief_relabels_once_with_one_comment(self):
        state = fresh_state()
        gh, starts, bits = scan([row(body=BAD)], state, Lint(('fail', PARTS)), start_lint=['Acceptance'])
        self.assertEqual(starts, [])
        self.assertEqual(len(gh.relabels()), 1)
        self.assertIn('ready-for-agent', gh.relabels()[0])
        self.assertEqual(len(gh.comments()), 1)
        self.assertIsNotNone(fix(state))
        self.assertIn('issue_needs_triage=1', bits)

    def test_row_11_post_failure_holds_at_ready_time_so_the_start_path_never_runs(self):
        state = fresh_state()
        gh, starts, _bits = scan([row(body=BAD)], state, Lint(('fail', PARTS)), gh=Gh(comment_rc=1),
                                 start_lint=['Acceptance'])
        self.assertEqual((starts, gh.relabels()), ([], []))
        self.assertIsNone(fix(state))
        self.assertTrue(reason(state).startswith('brief_lint_comment_failed'))

    def test_row_12_clean_body_with_failing_start_brief_only_defers(self):
        state = fresh_state()
        gh, starts, _bits = scan([row()], state, Lint(('clean', [])), start_lint=['Allowed files', 'Grill approved'])
        self.assertEqual((starts, gh.comments(), gh.relabels()), ([], [], []))
        self.assertIsNone(fix(state))
        self.assertEqual(reason(state), 'brief_lint: start brief missing Allowed files and Grill approved')


def sweep(state, fetched, body_lint, gh=None):
    """A pass whose ready list is empty, so issue 1's fix entry goes through the sweep."""
    return scan([], state, body_lint, gh=gh, fetch=lambda _repo, _number: fetched)


class Sweep(unittest.TestCase):
    def test_row_13_same_hash_does_nothing(self):
        state = seeded(NO_ACCEPTANCE)
        before = dict(fix(state))
        lint = Lint(('clean', []))
        gh, _starts, bits = sweep(state, {'state': 'OPEN', 'body': NO_ACCEPTANCE, 'comments': []}, lint)
        self.assertEqual((lint.calls, gh.calls), (0, []))
        self.assertEqual(fix(state), before)
        self.assertFalse([b for b in bits if b.startswith('lint_sweep')], bits)

    def test_row_14_new_clean_body_removes_the_entry(self):
        state = seeded(NO_ACCEPTANCE)
        _gh, _starts, bits = sweep(state, {'state': 'OPEN', 'body': BRIEF, 'comments': []}, Lint(('clean', [])))
        self.assertIsNone(fix(state))
        self.assertIn('lint_sweep=1:clean', bits)

    def test_row_15_new_failing_body_posts_a_new_comment_and_updates_the_entry(self):
        state = seeded(NO_ACCEPTANCE)
        edited = NO_ACCEPTANCE + '\nmore text\n'
        gh, _starts, _bits = sweep(state, {'state': 'OPEN', 'body': edited, 'comments': []}, Lint(('fail', PARTS)))
        self.assertEqual(len(gh.comments()), 1)
        self.assertEqual(fix(state)['hash'], digest(edited))
        self.assertEqual(gh.relabels(), [])

    def test_row_16_post_failure_leaves_the_old_entry(self):
        state = seeded(NO_ACCEPTANCE)
        before = dict(fix(state))
        edited = NO_ACCEPTANCE + '\nmore text\n'
        _gh, _starts, bits = sweep(state, {'state': 'OPEN', 'body': edited, 'comments': []}, Lint(('fail', PARTS)),
                                   gh=Gh(comment_rc=1))
        self.assertEqual(fix(state), before)
        self.assertIsNone(reason(state))  # a sweep hold never defers: the issue is not on the ready list
        self.assertIn('lint_sweep=1:fail:hold', bits)

    def test_row_17_closed_issue_removes_the_entry_and_the_cache(self):
        state = seeded(NO_ACCEPTANCE)
        sweep(state, {'state': 'CLOSED', 'body': NO_ACCEPTANCE, 'comments': []}, Lint(('fail', PARTS)))
        self.assertIsNone(fix(state))
        self.assertIsNone(cache(state))

    def test_row_18_fetch_failure_or_tool_error_leaves_the_entry(self):
        state = seeded(NO_ACCEPTANCE)
        before = dict(fix(state))
        _gh, _starts, bits = sweep(state, None, Lint(('fail', PARTS)))
        self.assertEqual(fix(state), before)
        self.assertIn('lint_sweep_fetch_fail=1', bits)
        edited = NO_ACCEPTANCE + '\nmore text\n'
        _gh, _starts, bits = sweep(state, {'state': 'OPEN', 'body': edited, 'comments': []}, Lint(('tool_error', [])))
        self.assertEqual(fix(state), before)
        self.assertIn('lint_sweep=1:tool_error:hold', bits)


class OldComment(unittest.TestCase):
    def test_row_19_old_unmarked_comment_gets_one_marked_comment_then_the_entry(self):
        state = fresh_state()
        issue = row(body=NO_ACCEPTANCE, comments=['brief-lint: Acceptance'])
        gh, _starts, _bits = scan([issue], state, Lint(('fail', PARTS)))
        self.assertEqual(len(gh.comments()), 1)
        self.assertIsNotNone(fix(state))
        # The marked comment is now on the issue, so a fresh state (no entry, no cache) does not post again.
        marked = gh.comments()[0][gh.comments()[0].index('--body') + 1]
        again = fresh_state()
        gh2, _starts, _bits = scan([row(body=NO_ACCEPTANCE, comments=['brief-lint: Acceptance', marked])], again,
                                   Lint(('fail', PARTS)))
        self.assertEqual(gh2.comments(), [])
        self.assertIsNotNone(fix(again))


class Recovery(unittest.TestCase):
    def test_comment_failure_hold_clears_once_the_comment_posts(self):
        state = fresh_state()
        scan([row(body=BAD)], state, Lint(('fail', PARTS)), gh=Gh(comment_rc=1))
        self.assertTrue(reason(state).startswith('brief_lint_comment_failed'))
        _gh, starts, _bits = scan([row(body=BAD)], state, Lint(('fail', PARTS)), now=NOW + 600)
        self.assertIsNotNone(fix(state))
        self.assertNotEqual(reason(state) or '', 'brief_lint_comment_failed: missing Acceptance')
        self.assertEqual(len(starts), 1)


FOUR = ['Out of scope', 'Verify', 'Allowed files', 'Grill approved']


class LongReasons(unittest.TestCase):
    """A brief_lint hold names every part, past the 80 character cap other reasons keep."""

    def test_comment_failed_hold_keeps_four_parts(self):
        state = fresh_state()
        scan([row(body=BAD)], state, Lint(('fail', FOUR)), gh=Gh(comment_rc=1))
        self.assertEqual(reason(state), 'brief_lint_comment_failed: missing ' + ' and '.join(FOUR))

    def test_start_brief_hold_keeps_four_parts(self):
        state = fresh_state()
        scan([row()], state, Lint(('clean', [])), start_lint=FOUR)
        self.assertEqual(reason(state), 'brief_lint: start brief missing ' + ' and '.join(FOUR))

    def test_other_reasons_keep_the_80_cap(self):
        self.assertEqual(len(fw.skip_reason_text('x' * 200)), 80)
        self.assertEqual(len(fw.skip_reason_text('brief_lint' + 'x' * 200)), 160)


class EditedBodyPostFails(unittest.TestCase):
    def test_old_entry_stays_while_the_new_comment_did_not_post(self):
        # Same rule as row 16 at ready time: the entry still names the last body whose comment is on the issue.
        state = seeded(BAD)
        before = dict(fix(state))
        edited = BAD + '\nmore text\n'
        _gh, starts, _bits = scan([row(body=edited)], state, Lint(('fail', PARTS)), gh=Gh(comment_rc=1))
        self.assertEqual(fix(state), before)
        self.assertEqual(reason(state), 'brief_lint_comment_failed: missing Acceptance')
        self.assertEqual(starts, [])


class LintIssueBody(unittest.TestCase):
    def run_lint(self, returncode=None, stdout='', error=None):
        def run(*_a, **_k):
            if error:
                raise error
            return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr='')
        return fw.lint_issue_body('body', run=run)

    def test_exit_0_is_clean_and_exit_1_names_the_parts(self):
        self.assertEqual(self.run_lint(0), ('clean', []))
        out = 'brief-lint: missing Out of scope\nbrief-lint: missing Allowed files\n'
        self.assertEqual(self.run_lint(1, out), ('fail', ['Out of scope', 'Allowed files']))

    def test_any_other_exit_timeout_or_os_error_is_tool_error(self):
        self.assertEqual(self.run_lint(2), ('tool_error', []))
        self.assertEqual(self.run_lint(error=subprocess.TimeoutExpired('bash', 30)), ('tool_error', []))
        self.assertEqual(self.run_lint(error=OSError('gone')), ('tool_error', []))

    def test_real_brief_lint_passes_a_full_body_and_fails_one_without_acceptance(self):
        self.assertEqual(fw.lint_issue_body(BRIEF), ('clean', []))
        verdict, parts = fw.lint_issue_body(NO_ACCEPTANCE)
        self.assertEqual(verdict, 'fail')
        self.assertTrue(any('Acceptance' in p for p in parts), parts)


if __name__ == '__main__':
    unittest.main()
