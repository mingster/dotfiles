"""#3304: 2m ship fallback/retry, post-verdict resolution bypass, and one stale-main head-checks rerun."""
import importlib.util
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_3304', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

REPO = 'acme/app'
NOW = 1_700_000_000.0
HEAD = 'a' * 40


def iso_at(epoch):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(epoch))


def scan_config(root):
    return {
        'issue_scan': {
            'enabled': True,
            'repos': [REPO],
            'run': 'run_3304',
            'from_terminal': 'term',
            'host': 'local',
            'agent': 'antigravity',
            'model': 'gemini-helium-high',
            'repo_roots': {REPO: root},
        },
        'host_caps': {'local': 4},
    }


def verified_pr(number=10, head=HEAD, verdict_at=NOW, extra_comments=()):
    comments = [
        {'body': 'Review: PASS head=%s model=opus' % head, 'createdAt': iso_at(verdict_at - 30)},
        {
            'body': 'Verdict: PASS+NOTES head=%s verifier=ctx_v author=ctx_a agent=claude model=opus\n\nNotes:\n- check cap' % head,
            'createdAt': iso_at(verdict_at),
        },
    ]
    comments.extend(extra_comments)
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': head,
        'headRefName': 'issue-%d' % number,
        'statusCheckRollup': [{'name': 'checks', 'conclusion': 'SUCCESS', 'status': 'COMPLETED'}],
        'comments': comments,
        'labels': [],
        'mergeable': 'MERGEABLE',
        'files': [{'path': 'script/app.py', 'additions': 50, 'deletions': 5}],
        'body': '## Verification\n$ pytest\nexit 0\nBuilder: agent=antigravity model=gemini-helium-high',
    }


def run_scan(pr_row, state, now, root='/tmp/app', start_rc=0, detached_rc=0, checks_lock_live=None):
    ship_starts = []
    detached_starts = []
    notices, bits = fw.issue_scan_pass(
        scan_config(root),
        state,
        now,
        [],
        list_issues=lambda _r: [],
        pr_fetch=lambda _r: [pr_row],
        gate_check=lambda _c: True,
        admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
        start_worker=lambda cmd: (ship_starts.append(cmd), start_rc)[1],
        start_detached=lambda cmd, extra_env=None: (detached_starts.append(cmd), detached_rc)[1],
        checks_lock_live=checks_lock_live or (lambda _root: False),
    )
    return ship_starts, detached_starts, notices, bits


def init_repo_with_origin_main(path):
    subprocess.run(['git', 'init', '-q', path], check=True)
    subprocess.run(['git', '-C', path, 'config', 'user.email', 'test@example.com'], check=True)
    subprocess.run(['git', '-C', path, 'config', 'user.name', 'Test'], check=True)
    subprocess.run(['git', '-C', path, 'commit', '--allow-empty', '-m', 'main-1', '-q'], check=True)
    sha1 = subprocess.run(['git', '-C', path, 'rev-parse', 'HEAD'], capture_output=True, text=True, check=True).stdout.strip()
    subprocess.run(['git', '-C', path, 'update-ref', 'refs/remotes/origin/main', sha1], check=True)
    return sha1


def advance_origin_main(path, message):
    subprocess.run(['git', '-C', path, 'commit', '--allow-empty', '-m', message, '-q'], check=True)
    sha = subprocess.run(['git', '-C', path, 'rev-parse', 'HEAD'], capture_output=True, text=True, check=True).stdout.strip()
    subprocess.run(['git', '-C', path, 'update-ref', 'refs/remotes/origin/main', sha], check=True)
    return sha


class FastShipFallbackAndRetry(unittest.TestCase):
    def test_constants_are_two_minutes(self):
        self.assertEqual(fw.SHIP_FALLBACK_AFTER, 120)
        self.assertEqual(fw.SHIP_RETRY_AFTER, 120)

    def test_fallback_waits_at_60s_and_ships_at_121s_without_resolution(self):
        row = verified_pr(verdict_at=NOW)
        state = {'issue_scan_backlog_sweep_at': NOW + 300}

        starts_60, _, _, bits_60 = run_scan(row, state, NOW + 60)
        self.assertEqual(starts_60, [])
        self.assertIn('ship_wait=10', bits_60)

        starts_121, _, _, bits_121 = run_scan(row, state, NOW + 121)
        self.assertEqual(len(starts_121), 1, bits_121)
        self.assertIn('ship_start=' + HEAD[:8], bits_121)

    def test_transient_retry_waits_at_60s_and_retries_at_121s(self):
        row = verified_pr(verdict_at=NOW - 300)
        state = {'issue_scan_backlog_sweep_at': NOW + 600}
        transient = fw.BabysitStartResult(1, 'ship: refused: gh pr merge failed for PR 10: HTTP 502')

        starts_0, _, notices_0, _ = run_scan(row, state, NOW, start_rc=transient)
        self.assertEqual(len(starts_0), 1)
        self.assertTrue(any('retry in 2m' in str(n) for n in notices_0), notices_0)

        starts_60, _, _, _ = run_scan(row, state, NOW + 60, start_rc=0)
        self.assertEqual(starts_60, [])

        starts_121, _, _, bits_121 = run_scan(row, state, NOW + 121, start_rc=0)
        self.assertEqual(len(starts_121), 1, bits_121)
        self.assertIn('ship_start=' + HEAD[:8], bits_121)


class PostVerdictResolutionBypass(unittest.TestCase):
    def test_post_verdict_verified_safe_bypasses_120s_wait_immediately(self):
        row = verified_pr(
            verdict_at=NOW,
            extra_comments=[{'body': 'verified safe: cap bounded in unit test', 'createdAt': iso_at(NOW + 5)}],
        )
        self.assertTrue(fw.has_post_verdict_resolution(row))
        state = {'issue_scan_backlog_sweep_at': NOW + 300}
        starts, _, _, bits = run_scan(row, state, NOW + 10)
        self.assertEqual(len(starts), 1, bits)
        self.assertNotIn('ship_wait=10', bits)
        self.assertIn('ship_start=' + HEAD[:8], bits)

    def test_post_verdict_countersign_bypasses_120s_wait_immediately(self):
        row = verified_pr(
            verdict_at=NOW,
            extra_comments=[{'body': 'Countersign: Elon head=%s reason=ok' % HEAD, 'createdAt': iso_at(NOW + 5)}],
        )
        self.assertTrue(fw.has_post_verdict_resolution(row))
        state = {'issue_scan_backlog_sweep_at': NOW + 300}
        starts, _, _, bits = run_scan(row, state, NOW + 10)
        self.assertEqual(len(starts), 1, bits)
        self.assertNotIn('ship_wait=10', bits)
        self.assertIn('ship_start=' + HEAD[:8], bits)

    def test_post_verdict_verified_safe_clears_prior_gate_refusal(self):
        row = verified_pr(verdict_at=NOW - 300)
        state = {'issue_scan_backlog_sweep_at': NOW + 300}
        refused = fw.BabysitStartResult(1, 'ship: refused: PASS+NOTES has 1 note(s), only 0 addressed')
        starts_1, _, _, _ = run_scan(row, state, NOW, start_rc=refused)
        self.assertEqual(len(starts_1), 1)
        starts_2, _, _, _ = run_scan(row, state, NOW + 10, start_rc=0)
        self.assertEqual(starts_2, [])
        row['comments'].append({'body': 'verified safe: checked cap', 'createdAt': iso_at(NOW + 15)})
        starts_3, _, _, bits_3 = run_scan(row, state, NOW + 20, start_rc=0)
        self.assertEqual(len(starts_3), 1, bits_3)
        self.assertIn('ship_start=' + HEAD[:8], bits_3)

    def test_minimized_pre_verdict_inline_or_unrelated_comments_do_not_bypass(self):
        cases = [
            ('minimized_verified_safe', [
                {'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % HEAD, 'createdAt': iso_at(NOW)},
                {'body': 'verified safe: hidden', 'createdAt': iso_at(NOW + 5), 'isMinimized': True},
            ]),
            ('minimized_countersign', [
                {'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % HEAD, 'createdAt': iso_at(NOW)},
                {'body': 'Countersign: Elon head=%s reason=old' % HEAD, 'createdAt': iso_at(NOW + 5), 'minimized': True},
            ]),
            ('pre_verdict_verified_safe', [
                {'body': 'verified safe: for older verdict', 'createdAt': iso_at(NOW - 10)},
                {'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % HEAD, 'createdAt': iso_at(NOW)},
            ]),
            ('inline_in_verdict_only', [
                {'body': 'Verdict: PASS+NOTES head=%s verifier=ctx_v author=ctx_a\n\n- verified safe: inline' % HEAD, 'createdAt': iso_at(NOW)},
            ]),
            ('unrelated_comment', [
                {'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % HEAD, 'createdAt': iso_at(NOW)},
                {'body': 'Looks good to me', 'createdAt': iso_at(NOW + 5)},
            ]),
            ('checks_receipt_mentioning_phrase', [
                {'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % HEAD, 'createdAt': iso_at(NOW)},
                {'body': 'Checks: PASS head=%s\n\ntest verified safe: ok' % HEAD, 'createdAt': iso_at(NOW + 5)},
            ]),
        ]
        for label, comments in cases:
            with self.subTest(case=label):
                row = verified_pr(verdict_at=NOW)
                row['comments'] = list(comments)
                self.assertFalse(fw.has_post_verdict_resolution(row), label)
                state = {'issue_scan_backlog_sweep_at': NOW + 300}
                starts, _, _, bits = run_scan(row, state, NOW + 60)
                self.assertEqual(starts, [], (label, bits))
                self.assertIn('ship_wait=10', bits, (label, bits))


class StaleMainChecksRerun(unittest.TestCase):
    def _failing_pr(self, head, main_sha, pr_num=22):
        return {
            'number': pr_num,
            'state': 'OPEN',
            'isDraft': False,
            'headRefOid': head,
            'headRefName': 'issue-%d' % pr_num,
            'statusCheckRollup': [],
            'comments': [
                {
                    'body': 'Checks: FAIL head=%s main=%s\n\nCommand: bun test\nResult: exit 1' % (head, main_sha),
                    'createdAt': iso_at(NOW - 600),
                },
            ],
            'labels': [],
            'mergeable': 'MERGEABLE',
            'files': [{'path': 'script/app.py', 'additions': 5, 'deletions': 1}],
            'body': '## Verification\n$ pytest\nexit 0\nBuilder: agent=antigravity model=gemini-helium-high',
        }

    def test_stale_main_triggers_once_per_head_and_main_pair(self):
        with tempfile.TemporaryDirectory() as td:
            old_main = init_repo_with_origin_main(td)
            new_main = advance_origin_main(td, 'fix main-red')
            row = self._failing_pr(HEAD, old_main)
            state = {'issue_scan_backlog_sweep_at': NOW + 300}

            # First pass after origin/main advances triggers 1 head-checks rerun and skips rework on that pass.
            ship_1, hc_1, _, bits_1 = run_scan(row, state, NOW, root=td)
            self.assertEqual(ship_1, [], bits_1)
            self.assertEqual(len(hc_1), 1, bits_1)
            self.assertTrue(any('head-checks.sh' in p for p in hc_1[0]), hc_1[0])
            self.assertIn('head_checks_stale_main=' + HEAD[:8], bits_1)
            self.assertIn('head_checks_start=' + HEAD[:8], bits_1)
            self.assertIn(fw.stale_main_rerun_key(HEAD, new_main), state['head_checks_stale_main_reruns'][REPO])

            # Second pass for the same (head, current_main) does NOT rerun head-checks again.
            _, hc_2, _, bits_2 = run_scan(row, state, NOW + 300, root=td)
            self.assertEqual(hc_2, [], bits_2)
            self.assertNotIn('head_checks_stale_main=' + HEAD[:8], bits_2)

            # When origin/main advances again to a newer SHA, one more rerun is allowed for the new pair.
            newer_main = advance_origin_main(td, 'second main fix')
            _, hc_3, _, bits_3 = run_scan(row, state, NOW + 600, root=td)
            self.assertEqual(len(hc_3), 1, bits_3)
            self.assertIn(fw.stale_main_rerun_key(HEAD, newer_main), state['head_checks_stale_main_reruns'][REPO])

            # And not a second time for (head, newer_main).
            _, hc_4, _, bits_4 = run_scan(row, state, NOW + 900, root=td)
            self.assertEqual(hc_4, [], bits_4)

    def test_current_main_or_missing_main_never_reruns(self):
        with tempfile.TemporaryDirectory() as td:
            current_main = init_repo_with_origin_main(td)
            state = {'issue_scan_backlog_sweep_at': NOW + 300}

            # Checks: FAIL already ran against current origin/main -> no rerun.
            same_main_pr = self._failing_pr(HEAD, current_main, pr_num=23)
            _, hc_same, _, bits_same = run_scan(same_main_pr, state, NOW, root=td)
            self.assertEqual(hc_same, [], bits_same)

            # Checks: FAIL without main=<sha> -> no rerun.
            no_main_pr = self._failing_pr(HEAD, current_main, pr_num=24)
            no_main_pr['comments'][0]['body'] = 'Checks: FAIL head=%s\n\nResult: exit 1' % HEAD
            _, hc_none, _, bits_none = run_scan(no_main_pr, state, NOW, root=td)
            self.assertEqual(hc_none, [], bits_none)

    def test_stale_main_with_review_fail_or_newer_checks_pass_does_not_rerun(self):
        with tempfile.TemporaryDirectory() as td:
            old_main = init_repo_with_origin_main(td)
            advance_origin_main(td, 'fix main-red')
            state = {'issue_scan_backlog_sweep_at': NOW + 300}

            # Newer Checks: PASS supersedes older Checks: FAIL -> no rerun.
            passed_pr = self._failing_pr(HEAD, old_main, pr_num=25)
            passed_pr['comments'].append({
                'body': 'Checks: PASS head=%s main=%s' % (HEAD, old_main),
                'createdAt': iso_at(NOW - 100),
            })
            _, hc_pass, _, bits_pass = run_scan(passed_pr, state, NOW, root=td)
            self.assertEqual(hc_pass, [], bits_pass)

            # Review: FAIL at head -> no stale-main head-checks rerun.
            review_fail_pr = self._failing_pr(HEAD, old_main, pr_num=26)
            review_fail_pr['comments'].append({
                'body': 'Review: FAIL head=%s model=opus' % HEAD,
                'createdAt': iso_at(NOW - 100),
            })
            _, hc_rev, _, bits_rev = run_scan(review_fail_pr, state, NOW, root=td)
            self.assertEqual(hc_rev, [], bits_rev)


if __name__ == '__main__':
    unittest.main()
