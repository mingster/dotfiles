"""#2310: settle_body_lint is the one owner of "the issue body fails brief-lint". One test per state table row of the brief,
each driven through a real _issue_scan_pass (rows 13 to 18 through its sweep). The W5 text lives in elon-tick.test.sh."""
import hashlib
import importlib.util
import re
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_2310', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import BRIEF, REPO, issue_row, scan_config  # noqa: E402

NOW = 1000
BAD = 'a body the fake lint fails'
BAD2 = 'the same body after an edit, still failing'
FIXED = BRIEF + '\nThe body after the fix.\n'  # a full brief, so the start is eligible


def h(body):
    return hashlib.sha256(body.encode('utf-8')).hexdigest()


def row(number, body=BRIEF, comments=()):
    out = issue_row(number, '2026-01-02T00:00:00Z')
    out['body'] = body
    out['comments'] = [{'body': c} for c in comments]
    return out


class Lint:
    """Fake brief-lint on the body: BAD and BAD2 fail, TOOL is a tool error, anything else is clean. Records each run."""
    TOOL = 'a body brief-lint cannot read'

    def __init__(self):
        self.calls = []

    def __call__(self, body):
        self.calls.append(body)
        if body == self.TOOL:
            return 'tool_error', []
        if body == BAD:
            return 'fail', ['Acceptance']
        if body == BAD2:
            return 'fail', ['Acceptance', 'Allowed files']
        return 'clean', []


class Gh:
    """Fake act: records each gh call and answers with comment_rc for a comment, 0 for anything else."""

    def __init__(self, comment_rc=0):
        self.calls, self.comment_rc = [], comment_rc

    def __call__(self, command):
        self.calls.append(command)
        return self.comment_rc if command[:3] == ['gh', 'issue', 'comment'] else 0

    def comments(self):
        return [c[c.index('--body') + 1] for c in self.calls if c[:3] == ['gh', 'issue', 'comment']]

    def relabels(self):
        return [c for c in self.calls if c[:3] == ['gh', 'issue', 'edit'] and 'needs-triage' in c]


def scan(issues, state=None, lint=None, gh=None, start_lint=(), start=0, view=None):
    """One real _issue_scan_pass. start_lint is what brief_lint_missing says about the start brief."""
    state = {'issue_scan_backlog_sweep_at': 1} if state is None else state
    lint = Lint() if lint is None else lint
    gh = Gh() if gh is None else gh
    starts = []
    with patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'start_fits_pass', return_value=True), \
            patch.object(fw, 'brief_lint_missing', return_value=list(start_lint)) as start_lint_mock:
        fw.begin_pass_counts()
        _notices, bits = fw._issue_scan_pass(
            scan_config('/work/app'), state, NOW, [],
            pr_fetch=lambda _r: [], list_issues=lambda _r: list(issues), list_claimed=lambda _r: [],
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=lambda command: starts.append(command) or start, act=gh,
            lint_body=lint, view_issue=view or (lambda _r, _n: None),
        )
    return state, bits, starts, gh, lint, start_lint_mock


def fix(state, number):
    return (state.get('issue_scan_lint_fix') or {}).get(REPO, {}).get(str(number))


def cache(state, number):
    return (state.get('issue_scan_body_lint') or {}).get(REPO, {}).get(str(number))


def deferred(state, number):
    return ((state.get('issue_scan_deferred') or {}).get(REPO, {}).get(str(number)) or {}).get('reason')


def skip(state, number):
    """The reason elon-tick reads (issue_scan_skips), so its W5 prefixes match what fleet-watch really writes."""
    return ((state.get('issue_scan_skips') or {}).get(REPO, {}).get(str(number)) or {}).get('reason')


def with_fix(body, parts=('Acceptance',), number=1, state=None):
    state = {'issue_scan_backlog_sweep_at': 1} if state is None else state
    state.setdefault('issue_scan_lint_fix', {}).setdefault(REPO, {})[str(number)] = {
        'hash': h(body), 'parts': list(parts), 'at': NOW - 60}
    return state


class ReadyTime(unittest.TestCase):
    def test_row_1_clean_body_no_entry_starts(self):
        state, _b, starts, gh, _l, _m = scan([row(1)])
        self.assertEqual(len(starts), 1)
        self.assertEqual(gh.comments(), [])
        self.assertIsNone(fix(state, 1))

    def test_row_2_fixed_body_removes_the_entry_and_starts(self):
        state, _b, starts, _gh, _l, _m = scan([row(1, body=FIXED)], state=with_fix(BAD))
        self.assertIsNone(fix(state, 1))
        self.assertEqual(len(starts), 1)

    def test_row_3_same_body_as_the_cache_runs_no_lint_and_posts_nothing(self):
        state = with_fix(BAD)
        state['issue_scan_body_lint'] = {REPO: {'1': {'hash': h(BAD), 'verdict': 'fail', 'parts': ['Acceptance'], 'at': NOW - 60}}}
        state, _b, starts, gh, lint, _m = scan([row(1, body=BAD, comments=[BRIEF])], state=state)
        self.assertEqual(lint.calls, [])
        self.assertEqual(gh.comments(), [])
        self.assertEqual(gh.relabels(), [])
        self.assertEqual(fix(state, 1)['hash'], h(BAD))
        self.assertEqual(len(starts), 1)  # the start brief comes from the passing Acceptance comment

    def test_row_4_failing_body_gets_one_marked_comment_and_an_entry(self):
        state, _b, _s, gh, _l, _m = scan([row(1, body=BAD, comments=[BRIEF])])
        self.assertEqual(gh.comments(), ['brief-lint: issue body missing Acceptance (body %s)\nbrief-lint: missing Acceptance' % h(BAD)[:12]])
        self.assertEqual(fix(state, 1), {'hash': h(BAD), 'parts': ['Acceptance'], 'at': NOW})
        self.assertEqual(gh.relabels(), [])

    def test_row_5_comment_post_failed_records_no_entry_and_holds(self):
        state, _b, starts, gh, _l, _m = scan([row(1, body=BAD, comments=[BRIEF])], gh=Gh(comment_rc=1))
        self.assertEqual(len(gh.comments()), 1)
        self.assertIsNone(fix(state, 1))
        self.assertEqual(gh.relabels(), [])
        self.assertEqual(deferred(state, 1), 'brief_lint_comment_failed: missing Acceptance')
        self.assertEqual(skip(state, 1), 'brief_lint_comment_failed: missing Acceptance')
        self.assertEqual(starts, [])

    def test_row_6_the_lint_reads_the_body_alone_not_a_passing_comment(self):
        # Real brief-lint.sh: the body has no Acceptance, a comment holds a full brief that the start uses.
        lint = fw.lint_issue_body
        state, _b, starts, gh, _l, _m = scan([row(1, body='just words', comments=[BRIEF])], lint=lint)
        self.assertEqual(len(gh.comments()), 1)
        first = gh.comments()[0].splitlines()[0]
        self.assertTrue(first.startswith('brief-lint: issue body missing Acceptance'), first)
        self.assertTrue(first.endswith('(body %s)' % h('just words')[:12]), first)
        self.assertIn('Acceptance', fix(state, 1)['parts'])
        self.assertEqual(len(starts), 1)

    def test_row_7_tool_error_records_nothing_and_holds(self):
        state, _b, starts, gh, _l, _m = scan([row(1, body=Lint.TOOL)])
        self.assertEqual(gh.calls, [])
        self.assertIsNone(fix(state, 1))
        self.assertIsNone(cache(state, 1))
        self.assertEqual(deferred(state, 1), 'brief_lint_tool_failed')
        self.assertEqual(skip(state, 1), 'brief_lint_tool_failed')
        self.assertEqual(starts, [])


class StartTime(unittest.TestCase):
    def test_row_8_a_start_keeps_the_entry(self):
        marked = 'brief-lint: issue body missing Acceptance (body %s)' % h(BAD)[:12]
        state, _b, starts, gh, _l, _m = scan([row(1, body=BAD, comments=[marked, BRIEF])], state=with_fix(BAD))
        self.assertEqual(len(starts), 1)
        self.assertEqual(gh.comments(), [])
        self.assertEqual(fix(state, 1)['hash'], h(BAD))

    def test_row_9_a_failed_start_keeps_the_entry(self):
        state, bits, starts, _gh, _l, _m = scan([row(1, body=BAD, comments=[BRIEF])], state=with_fix(BAD), start=1)
        self.assertEqual(len(starts), 1)
        self.assertTrue(any(b.startswith('issue_start_fail=1') for b in bits), bits)
        self.assertEqual(fix(state, 1)['hash'], h(BAD))

    def test_row_10_failing_start_brief_relabels_once_with_one_comment(self):
        state, bits, starts, gh, lint, _m = scan([row(1, body=BAD, comments=[BRIEF])], start_lint=['Acceptance'])
        self.assertEqual(len(gh.comments()), 1)
        self.assertEqual(len(gh.relabels()), 1)
        self.assertIn('--remove-label', gh.relabels()[0])
        self.assertEqual(lint.calls, [BAD])
        self.assertEqual(fix(state, 1)['hash'], h(BAD))
        self.assertIn('issue_needs_triage=1', bits)
        self.assertEqual(skip(state, 1), 'brief_lint: missing Acceptance')  # W3 only, never a W5 line
        self.assertEqual(starts, [])

    def test_row_11_comment_failed_holds_before_the_start_path(self):
        state, _b, starts, gh, _l, start_lint = scan([row(1, body=BAD, comments=[BRIEF])], gh=Gh(comment_rc=1),
                                                     start_lint=['Acceptance'])
        start_lint.assert_not_called()
        self.assertEqual(gh.relabels(), [])
        self.assertIsNone(fix(state, 1))
        self.assertEqual(deferred(state, 1), 'brief_lint_comment_failed: missing Acceptance')
        self.assertEqual(skip(state, 1), 'brief_lint_comment_failed: missing Acceptance')
        self.assertEqual(starts, [])
        # The next pass retries the comment, and once it lands the start path relabels.
        state, _b, _s, gh, lint, _m = scan([row(1, body=BAD, comments=[BRIEF])], state=state, start_lint=['Acceptance'])
        self.assertEqual(lint.calls, [])  # the verdict is cached, only the post is retried
        self.assertEqual(len(gh.comments()), 1)
        self.assertEqual(fix(state, 1)['hash'], h(BAD))
        self.assertEqual(len(gh.relabels()), 1)

    def test_row_12_clean_body_and_failing_start_brief_defers_with_no_comment(self):
        state, _b, starts, gh, _l, _m = scan([row(1)], start_lint=['Allowed files', 'Grill approved'])
        self.assertEqual(gh.calls, [])
        self.assertIsNone(fix(state, 1))
        self.assertEqual(deferred(state, 1), 'brief_lint: start brief missing Allowed files and Grill approved')
        self.assertEqual(skip(state, 1), 'brief_lint: start brief missing Allowed files and Grill approved')
        self.assertEqual(starts, [])


def view_of(body=None, state='OPEN', comments=()):
    calls = []

    def view(repo, number):
        calls.append((repo, number))
        if body is None:
            return None
        return {'state': state, 'body': body, 'comments': [{'body': c} for c in comments]}
    view.calls = calls
    return view


class Sweep(unittest.TestCase):
    """Issue 9 sits in needs-triage, so it is not in the ready list: the sweep reads it."""

    def sweep(self, view, gh=None):
        state = with_fix(BAD, number=9)
        state['issue_scan_body_lint'] = {REPO: {'9': {'hash': h(BAD), 'verdict': 'fail', 'parts': ['Acceptance'], 'at': NOW - 60}}}
        state, _b, _s, gh, lint, _m = scan([], state=state, view=view, gh=gh)
        self.assertEqual(view.calls, [(REPO, 9)])
        return state, gh, lint

    def test_row_13_same_body_does_nothing(self):
        state, gh, lint = self.sweep(view_of(BAD))
        self.assertEqual(lint.calls, [])
        self.assertEqual(gh.calls, [])
        self.assertEqual(fix(state, 9)['hash'], h(BAD))

    def test_row_14_new_clean_body_removes_the_entry(self):
        state, gh, _l = self.sweep(view_of(FIXED))
        self.assertIsNone(fix(state, 9))
        self.assertEqual(gh.calls, [])

    def test_row_15_new_failing_body_gets_a_new_comment_and_entry(self):
        state, gh, _l = self.sweep(view_of(BAD2))
        self.assertEqual(len(gh.comments()), 1)
        self.assertIn('(body %s)' % h(BAD2)[:12], gh.comments()[0].splitlines()[0])
        self.assertEqual(fix(state, 9)['hash'], h(BAD2))
        self.assertEqual(fix(state, 9)['parts'], ['Acceptance', 'Allowed files'])
        self.assertEqual(gh.relabels(), [])

    def test_row_16_new_failing_body_with_a_failed_post_keeps_the_old_entry(self):
        state, gh, _l = self.sweep(view_of(BAD2), gh=Gh(comment_rc=1))
        self.assertEqual(len(gh.comments()), 1)
        self.assertEqual(fix(state, 9), {'hash': h(BAD), 'parts': ['Acceptance'], 'at': NOW - 60})

    def test_row_17_closed_issue_drops_the_entry_and_the_cache(self):
        state, gh, _l = self.sweep(view_of(BAD, state='CLOSED'))
        self.assertIsNone(fix(state, 9))
        self.assertIsNone(cache(state, 9))
        self.assertEqual(gh.calls, [])

    def test_row_18_fetch_failure_or_tool_error_keeps_the_entry(self):
        for view in (view_of(None), view_of(Lint.TOOL)):
            state, gh, _l = self.sweep(view)
            self.assertEqual(fix(state, 9), {'hash': h(BAD), 'parts': ['Acceptance'], 'at': NOW - 60})
            self.assertEqual(gh.calls, [])


class OldComment(unittest.TestCase):
    def test_row_19_old_comment_without_marker_gets_one_marked_comment(self):
        old = 'brief-lint: Acceptance\nbrief-lint: missing Acceptance'
        state, _b, _s, gh, _l, _m = scan([row(1, body=BAD, comments=[old, BRIEF])])
        self.assertEqual(len(gh.comments()), 1)
        self.assertTrue(gh.comments()[0].splitlines()[0].endswith('(body %s)' % h(BAD)[:12]))
        self.assertEqual(fix(state, 1)['hash'], h(BAD))
        # A second pass sees the entry and posts nothing more.
        _st, _b, _s, gh, _l, _m = scan([row(1, body=BAD, comments=[old, BRIEF])], state=state)
        self.assertEqual(gh.comments(), [])


class LintTool(unittest.TestCase):
    def test_no_temp_file_is_a_tool_error(self):
        with patch.object(fw.tempfile, 'mkstemp', side_effect=OSError('no tmp')):
            self.assertEqual(fw.lint_issue_body('body'), ('tool_error', []))


class OneOwner(unittest.TestCase):
    def test_only_settle_body_lint_writes_the_lint_state(self):
        text = (Path(__file__).parent.parent / 'fleet-watch.py').read_text(encoding='utf-8')
        self.assertNotIn('issue_scan_brief_lint', text)
        funcs = re.split(r'\n(?=def )', text)
        holders = sorted({f.split('(', 1)[0][4:] for f in funcs
                          if f.startswith('def ') and ('issue_scan_lint_fix' in f or 'issue_scan_body_lint' in f)})
        self.assertEqual(holders, ['_issue_scan_pass', 'settle_body_lint'])
        scan_pass = next(f for f in funcs if f.startswith('def _issue_scan_pass('))
        self.assertNotIn('issue_scan_body_lint', scan_pass)
        self.assertNotIn("setdefault('issue_scan_lint_fix'", scan_pass)  # the sweep only reads entries
        posts = [f for f in funcs if "'gh', 'issue', 'comment'" in f]
        self.assertEqual([f.split('(', 1)[0][4:] for f in posts], ['settle_body_lint'])


if __name__ == '__main__':
    unittest.main()
