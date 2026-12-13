"""#2506: a Review or Verdict FAIL starts one architect-pm from fail-to-pm-brief.md, once per head."""
import importlib.util
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parent.parent.parent
spec = importlib.util.spec_from_file_location('fleet_watch', ROOT / 'script/fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import REPO, scan_config  # noqa: E402

HEAD = 'c' * 40
OLD = 'a' * 40
OLDER = 'b' * 40
URL = 'https://github.com/o/r/pull/9#issuecomment-1'
PICK = {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high'}}


def fail(label='Review', head=HEAD, rest='\nmissing test for the empty case', url=URL):
    return {'body': '%s: FAIL head=%s%s' % (label, head, rest), 'url': url, 'createdAt': '2026-12-13T00:00:00Z'}


def open_pr(comments=(), body='Closes #5\nBuilder: agent=claude model=opus', labels=(), checks=()):
    return {'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'headRefName': 'me/issue-5',
            'body': body, 'comments': list(comments), 'statusCheckRollup': list(checks),
            'labels': [{'name': n} for n in labels]}


def run_pass(prs, state=None, start=None, workers=(), mails=None):
    starts = []
    state = {'issue_scan_backlog_sweep_at': 1} if state is None else state

    def start_worker(command):
        starts.append(command)
        return start(command) if start else fw.BabysitStartResult(0, '', 'ctx_pm1')
    with patch.object(fw, 'rpc', side_effect=fake_rpc):
        notices, bits = fw.issue_scan_pass(
            scan_config('/work/app'), state, 1, list(workers),
            pr_fetch=lambda _r: prs, list_issues=lambda _r: [],
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=start_worker, act=lambda _c: 0, pick_fn=lambda role, **_kw: PICK,
            notify_worker=lambda terminal, text: (mails if mails is not None else []).append((terminal, text)) or True,
        )
    return starts, [str(n) for n in notices], bits, state


def live_builder(title='#5|fullstack-dev'):
    return {'terminal': 'term_builder', 'dispatchId': 'ctx_b', 'prNumber': 9, 'role': 'fullstack-dev',
            'workerState': 'running', '_repo': REPO, '_task_title': title}


def live_pm():
    return {'terminal': 'term_pm', 'dispatchId': 'ctx_pm0', 'role': 'architect-pm', 'workerState': 'running',
            '_repo': REPO, '_task_title': '#5|architect-pm'}


def arg(command, flag):
    return command[command.index(flag) + 1]


class FirstFailStartsPm(unittest.TestCase):
    def test_review_and_verdict_fail_start_one_pm_for_the_issue(self):
        for label in ('Review', 'Verdict'):
            starts, notices, bits, _st = run_pass([open_pr([fail(label)])])
            self.assertEqual(len(starts), 1, label)
            self.assertEqual(arg(starts[0], '--title'), '#5|architect-pm')
            self.assertNotIn('--on', starts[0])
            self.assertIn('FAIL: architect-pm started ctx_pm1 for #9', notices)
            self.assertIn('fail_pm_start=9', bits)

    def test_pm_avoids_the_builder_family(self):
        seen = []
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            fw.issue_scan_pass(
                scan_config('/work/app'), {'issue_scan_backlog_sweep_at': 1}, 1, [],
                pr_fetch=lambda _r: [open_pr([fail()])], list_issues=lambda _r: [],
                gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda _c: fw.BabysitStartResult(0, '', 'ctx_pm1'), act=lambda _c: 0,
                pick_fn=lambda role, **kw: seen.append((role, kw)) or PICK)
        self.assertEqual(seen, [('architect-pm', {'avoid_family': fw._avoid_family(('claude', 'opus'))})])

    def test_brief_holds_issue_pr_head_links_and_task_list(self):
        verdict = fail('Verdict', url='https://github.com/o/r/pull/9#issuecomment-2')
        starts, _n, _b, _st = run_pass([open_pr([fail(), verdict])])
        brief = Path(arg(starts[0], '--spec')).read_text(encoding='utf-8')
        for want in ('Refs %s#5' % REPO, 'PR #9', HEAD, URL, 'https://github.com/o/r/pull/9#issuecomment-2',
                     'Read every FAIL', 'rework', 'replace', '## Fix round', 'fail-first test', 'Allowed files',
                     'ready-for-agent', 'Start no builder'):
            self.assertIn(want, brief)

    def test_brief_passes_brief_lint(self):
        starts, _n, _b, _st = run_pass([open_pr([fail()])])
        lint = subprocess.run(['bash', str(ROOT / 'script/brief-lint.sh'), arg(starts[0], '--spec')],
                              capture_output=True, text=True)
        self.assertEqual(lint.returncode, 0, lint.stdout + lint.stderr)

    def test_second_failed_head_still_starts(self):
        starts, notices, _b, _st = run_pass([open_pr([fail(head=OLD), fail()])])
        self.assertEqual(len(starts), 1, notices)


class DedupAndCap(unittest.TestCase):
    def test_fail_on_a_head_already_marked_for_rework_still_starts_pm(self):
        for key in ('issue_scan_rework', 'issue_scan_rework_pending'):
            state = {'issue_scan_backlog_sweep_at': 1, key: {REPO: {HEAD: True}}}
            starts, notices, _b, _st = run_pass([open_pr([fail()])], state=state)
            self.assertEqual(len(starts), 1, (key, notices))
            self.assertTrue(any(str(n).startswith('FAIL: architect-pm started') for n in notices), (key, notices))

    def test_second_fail_at_the_same_head_starts_no_second_pm(self):
        state = {'issue_scan_backlog_sweep_at': 1}
        first, _n, _b, _st = run_pass([open_pr([fail()])], state=state)
        second, notices, _b, _st = run_pass([open_pr([fail(), fail('Verdict')])], state=state)
        self.assertEqual((len(first), second, notices), (1, [], []))

    def test_third_failed_head_starts_no_pm(self):
        starts, notices, _b, _st = run_pass([open_pr([fail(head=OLDER), fail(head=OLD), fail()])])
        self.assertEqual(starts, [])
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm') and 'two-fail rule' in n for n in notices),
                        notices)

    def test_needs_redesign_label_starts_no_pm(self):
        starts, notices, _b, _st = run_pass([open_pr([fail()], labels=('needs-redesign',))])
        self.assertEqual((starts, notices), ([], []))

    def test_mechanical_class_stays_with_the_builder(self):
        starts, notices, _b, _st = run_pass([open_pr([fail(rest='\nClass: mechanical agent=grok\n- [ ] catch it')])])
        self.assertEqual(starts, [])
        self.assertEqual(notices, ['FAIL: Class: mechanical, back to the builder: %s #9 %s' % (REPO, HEAD[:8])])

    def test_other_class_still_starts_pm(self):
        starts, _n, _b, _st = run_pass([open_pr([fail(rest='\nClass: design agent=grok\n- [ ] rethink')])])
        self.assertEqual(len(starts), 1)

    def test_paperwork_only_fail_starts_no_pm(self):
        rest = '\nCommand: check-pr-body.sh\n\n- [ ] add the Self-check output\n- [ ] add a changelog fragment'
        starts, notices, _b, _st = run_pass([open_pr([fail('Verdict', rest=rest)])])
        self.assertEqual(starts, [])
        self.assertTrue(any('paperwork only' in n for n in notices), notices)

    def test_code_fix_line_is_not_paperwork(self):
        rest = '\nCommand: pytest\n\n- [ ] add the Self-check output\n- [ ] handle an empty list in parse()'
        starts, _n, _b, _st = run_pass([open_pr([fail('Verdict', rest=rest)])])
        self.assertEqual(len(starts), 1)

    def test_a_request_to_add_tests_starts_pm(self):
        starts, notices, _b, _st = run_pass([open_pr([fail(rest='\n- [ ] add tests: cover empty input')])])
        self.assertEqual(len(starts), 1, notices)
        self.assertFalse(any('paperwork' in n for n in notices), notices)

    def test_code_fix_naming_the_builder_is_not_paperwork(self):
        for line in ('- [ ] repair builder timeout logic', '- [ ] fix builder: it drops the last test',
                     '- [ ] decisions table loses a row', '- [ ] readers list skips the first caller'):
            starts, notices, _b, _st = run_pass([open_pr([fail(rest='\n' + line)])])
            self.assertEqual(len(starts), 1, (line, notices))
            self.assertFalse(any('paperwork' in n for n in notices), (line, notices))

    def test_pr_body_header_lines_are_paperwork(self):
        for line in ('- [ ] add the Builder: line', '- [ ] add a `Builder:` line with the model',
                     '- [ ] Builder: agent=claude model=opus is missing', '- [ ] add the ## Readers section',
                     '- [ ] write Decisions: none', '- [ ] add a Tests: line', '- [ ] fill in the PR body'):
            starts, notices, _b, _st = run_pass([open_pr([fail(rest='\n' + line)])])
            self.assertEqual(starts, [], line)
            self.assertTrue(any('paperwork only' in n for n in notices), (line, notices))

    def test_pr_with_no_issue_keeps_the_digest_line(self):
        starts, notices, _b, _st = run_pass([open_pr([fail()], body='')])
        self.assertEqual(starts, [])
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm: %s #9' % REPO) for n in notices), notices)


class LiveBuilder(unittest.TestCase):
    def test_first_fail_mails_the_builder_and_starts_pm(self):
        mails = []
        starts, notices, bits, _st = run_pass([open_pr([fail()])], workers=[live_builder()], mails=mails)
        self.assertEqual([m[0] for m in mails], ['term_builder'])
        self.assertEqual(len(starts), 1, notices)
        self.assertEqual(arg(starts[0], '--title'), '#5|architect-pm')
        self.assertIn('FAIL: architect-pm started ctx_pm1 for #9', notices)
        self.assertIn('rework_fail_builder=9', bits)

    def test_second_pass_at_the_same_head_starts_and_mails_nothing(self):
        state, mails = {'issue_scan_backlog_sweep_at': 1}, []
        run_pass([open_pr([fail()])], state=state, workers=[live_builder()], mails=mails)
        starts, notices, _b, _st = run_pass([open_pr([fail(), fail('Verdict')])], state=state,
                                            workers=[live_builder()], mails=mails)
        self.assertEqual((starts, notices, len(mails)), ([], [], 1))

    def test_skipped_fails_start_no_pm_with_a_live_builder(self):
        cases = {
            'mechanical': [open_pr([fail(rest='\nClass: mechanical agent=grok\n- [ ] catch it')])],
            'paperwork': [open_pr([fail(rest='\n- [ ] add the Self-check output')])],
            'third head': [open_pr([fail(head=OLDER), fail(head=OLD), fail()])],
        }
        for name, prs in cases.items():
            mails = []
            starts, notices, bits, _st = run_pass(prs, workers=[live_builder()], mails=mails)
            self.assertEqual((starts, len(mails)), ([], 1), (name, notices))
            self.assertIn('rework_fail_builder=9', bits, name)
            self.assertFalse(any('architect-pm started' in n for n in notices), (name, notices))

    def test_refused_pm_start_beside_a_mailed_builder_keeps_the_digest_line(self):
        starts, notices, _b, _st = run_pass([open_pr([fail()])], workers=[live_builder()], mails=[],
                                            start=lambda _c: fw.BabysitStartResult(1, 'timed out after 180s'))
        self.assertEqual(len(starts), 1)
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm') and 'timed out after 180s' in n
                            for n in notices), notices)

    def test_builder_mailed_earlier_and_gone_gets_the_digest(self):
        state = {'issue_scan_backlog_sweep_at': 1, 'issue_scan_fail_mailed': {REPO: {HEAD: True}}}
        _s, notices, bits, _st = run_pass([open_pr([fail()], body='')], state=state)
        self.assertNotIn('rework_fail_builder=9', bits)
        self.assertIn('rework_fail_digest=9', bits)
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm') for n in notices), notices)

    def test_live_pm_on_the_issue_still_blocks_a_second_pm(self):
        starts, notices, _b, _st = run_pass([open_pr([fail()])], workers=[live_builder(), live_pm()], mails=[])
        self.assertEqual(starts, [])
        self.assertTrue(any('an architect-pm is already live on #5' in n for n in notices), notices)

    def test_needs_redesign_starts_no_pm_with_a_live_builder(self):
        mails = []
        starts, notices, _b, _st = run_pass([open_pr([fail()], labels=('needs-redesign',))],
                                            workers=[live_builder()], mails=mails)
        self.assertEqual((starts, notices, mails), ([], [], []))


class Refusal(unittest.TestCase):
    def test_refused_start_keeps_the_digest_line_with_the_reason(self):
        starts, notices, _b, _st = run_pass(
            [open_pr([fail()])], start=lambda _c: fw.BabysitStartResult(2, 'refused: duplicate live worker'))
        self.assertEqual(len(starts), 1)
        self.assertEqual(len(notices), 1, notices)
        self.assertTrue(notices[0].startswith('FAIL: send to architect-pm: %s #9 %s' % (REPO, HEAD[:8])))
        self.assertIn('refused: duplicate live worker', notices[0])

    def test_start_timeout_keeps_the_digest_line(self):
        starts, notices, _b, _st = run_pass(
            [open_pr([fail()])], start=lambda _c: fw.BabysitStartResult(1, 'timed out after 180s'))
        self.assertIn('timed out after 180s', notices[0])

    def test_no_free_pick_keeps_the_digest_line(self):
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            notices, _b = fw.issue_scan_pass(
                scan_config('/work/app'), {'issue_scan_backlog_sweep_at': 1}, 1, [],
                pr_fetch=lambda _r: [open_pr([fail()])], list_issues=lambda _r: [],
                gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda _c: self.fail('no start without a pick'), act=lambda _c: 0,
                pick_fn=lambda role, **_kw: None)
        self.assertTrue(str(notices[0]).startswith('FAIL: send to architect-pm'), notices)
        self.assertIn('no architect-pm model free', str(notices[0]))

    def test_full_host_keeps_the_digest_line(self):
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            notices, _b = fw.issue_scan_pass(
                scan_config('/work/app'), {'issue_scan_backlog_sweep_at': 1}, 1, [],
                pr_fetch=lambda _r: [open_pr([fail()])], list_issues=lambda _r: [],
                gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 4},
                start_worker=lambda _c: self.fail('no start on a full host'), act=lambda _c: 0,
                pick_fn=lambda role, **_kw: PICK)
        self.assertTrue(str(notices[0]).startswith('FAIL: send to architect-pm'), notices)
        self.assertIn('host_cap', str(notices[0]))


if __name__ == '__main__':
    unittest.main()
