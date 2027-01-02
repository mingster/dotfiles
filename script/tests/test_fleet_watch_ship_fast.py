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


def init_remote_and_clones(base_dir):
    """Create a bare origin remote, a local checkout (never fetched later), and a pusher clone."""
    base = Path(base_dir)
    remote = str(base / 'origin.git')
    pusher = str(base / 'pusher')
    local = str(base / 'local')
    subprocess.run(['git', 'init', '--bare', '-q', '-b', 'main', remote], check=True)
    subprocess.run(['git', 'clone', '-q', remote, pusher], check=True)
    subprocess.run(['git', '-C', pusher, 'config', 'user.email', 'test@example.com'], check=True)
    subprocess.run(['git', '-C', pusher, 'config', 'user.name', 'Test'], check=True)
    subprocess.run(['git', '-C', pusher, 'commit', '--allow-empty', '-m', 'main-1', '-q'], check=True)
    subprocess.run(['git', '-C', pusher, 'push', '-q', 'origin', 'main'], check=True)
    sha1 = subprocess.run(['git', '-C', pusher, 'rev-parse', 'HEAD'], capture_output=True, text=True, check=True).stdout.strip()
    subprocess.run(['git', 'clone', '-q', remote, local], check=True)
    return remote, pusher, local, sha1


def push_remote_main(pusher, message):
    """Advance main ONLY on the remote origin; the local checkout keeps its stale origin/main ref."""
    subprocess.run(['git', '-C', pusher, 'commit', '--allow-empty', '-m', message, '-q'], check=True)
    subprocess.run(['git', '-C', pusher, 'push', '-q', 'origin', 'main'], check=True)
    return subprocess.run(['git', '-C', pusher, 'rev-parse', 'HEAD'], capture_output=True, text=True, check=True).stdout.strip()


class FastShipFallbackAndRetry(unittest.TestCase):
    def test_constants_match_fast_fallback_and_retry(self):
        self.assertEqual(fw.SHIP_FALLBACK_AFTER, 30)
        self.assertEqual(fw.SHIP_RETRY_AFTER, 120)

    def test_fallback_waits_at_15s_and_ships_at_31s_without_resolution(self):
        row = verified_pr(verdict_at=NOW)
        state = {'issue_scan_backlog_sweep_at': NOW + 300}

        starts_15, _, _, bits_15 = run_scan(row, state, NOW + 15)
        self.assertEqual(starts_15, [])
        self.assertIn('ship_wait=10', bits_15)

        starts_31, _, _, bits_31 = run_scan(row, state, NOW + 31)
        self.assertEqual(len(starts_31), 1, bits_31)
        self.assertIn('ship_start=' + HEAD[:8], bits_31)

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
                starts, _, _, bits = run_scan(row, state, NOW + 15)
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

    def test_stale_main_moves_only_on_remote_triggers_once_per_head_and_main_pair(self):
        with tempfile.TemporaryDirectory() as td:
            _remote, pusher, local, old_main = init_remote_and_clones(td)
            new_main = push_remote_main(pusher, 'fix main-red')
            # Local clone still has stale origin/main == old_main (never fetched).
            local_ref = subprocess.run(
                ['git', '-C', local, 'rev-parse', 'refs/remotes/origin/main'],
                capture_output=True, text=True, check=True,
            ).stdout.strip()
            self.assertEqual(local_ref, old_main)

            row = self._failing_pr(HEAD, old_main)
            state = {'issue_scan_backlog_sweep_at': NOW + 300}

            # First pass after remote main advances triggers 1 head-checks rerun and skips rework on that pass.
            ship_1, hc_1, _, bits_1 = run_scan(row, state, NOW, root=local)
            self.assertEqual(ship_1, [], bits_1)
            self.assertEqual(len(hc_1), 1, bits_1)
            self.assertTrue(any('head-checks.sh' in p for p in hc_1[0]), hc_1[0])
            self.assertIn('head_checks_stale_main=' + HEAD[:8], bits_1)
            self.assertIn('head_checks_start=' + HEAD[:8], bits_1)
            self.assertIn(fw.stale_main_rerun_key(HEAD, new_main), state['head_checks_stale_main_reruns'][REPO])

            # While that rerun is still running (lock live), next pass neither reruns again nor spawns rework.
            worker_in_flight, hc_in_flight, _, bits_in_flight = run_scan(
                row, state, NOW + 120, root=local, checks_lock_live=lambda _r: True,
            )
            self.assertEqual(worker_in_flight, [], bits_in_flight)
            self.assertEqual(hc_in_flight, [], bits_in_flight)
            self.assertIn('head_checks_stale_main_running=' + HEAD[:8], bits_in_flight)

            # Once lock drops, same (head, current_main) does NOT rerun head-checks a second time.
            _, hc_2, _, bits_2 = run_scan(row, state, NOW + 300, root=local)
            self.assertEqual(hc_2, [], bits_2)
            self.assertNotIn('head_checks_stale_main=' + HEAD[:8], bits_2)

            # When remote main advances again to a newer SHA, one more rerun is allowed for the new pair.
            newer_main = push_remote_main(pusher, 'second main fix')
            _, hc_3, _, bits_3 = run_scan(row, state, NOW + 600, root=local)
            self.assertEqual(len(hc_3), 1, bits_3)
            self.assertIn(fw.stale_main_rerun_key(HEAD, newer_main), state['head_checks_stale_main_reruns'][REPO])

            # And not a second time for (head, newer_main).
            _, hc_4, _, bits_4 = run_scan(row, state, NOW + 900, root=local)
            self.assertEqual(hc_4, [], bits_4)

    def test_reverse_case_local_behind_remote_main_does_not_falsely_rerun(self):
        with tempfile.TemporaryDirectory() as td:
            _remote, pusher, local, _old_main = init_remote_and_clones(td)
            remote_main = push_remote_main(pusher, 'newer commit tested on another host')
            # Receipt already ran against remote_main, while local clone's origin/main is still behind.
            row = self._failing_pr(HEAD, remote_main, pr_num=28)
            state = {'issue_scan_backlog_sweep_at': NOW + 300}
            _, hc, _, bits = run_scan(row, state, NOW, root=local)
            self.assertEqual(hc, [], bits)
            self.assertNotIn('head_checks_stale_main=' + HEAD[:8], bits)

    def test_failed_remote_lookup_never_reruns(self):
        with tempfile.TemporaryDirectory() as td:
            _remote, _pusher, local, old_main = init_remote_and_clones(td)
            subprocess.run(['git', '-C', local, 'remote', 'set-url', 'origin', '/nonexistent/origin.git'], check=True)
            row = self._failing_pr(HEAD, old_main, pr_num=29)
            state = {'issue_scan_backlog_sweep_at': NOW + 300}
            self.assertIsNone(fw.repo_origin_main_sha(local))
            _, hc, _, bits = run_scan(row, state, NOW, root=local)
            self.assertEqual(hc, [], bits)

    def test_lock_live_waits_and_failed_start_does_not_consume_stale_main_slot(self):
        with tempfile.TemporaryDirectory() as td:
            _remote, pusher, local, old_main = init_remote_and_clones(td)
            new_main = push_remote_main(pusher, 'fix main-red')
            row = self._failing_pr(HEAD, old_main, pr_num=30)
            state = {'issue_scan_backlog_sweep_at': NOW + 300}

            # Another head-checks is running: waits without recording the rerun key or spawning rework.
            w_lock, hc_lock, _, bits_lock = run_scan(row, state, NOW, root=local, checks_lock_live=lambda _r: True)
            self.assertEqual((w_lock, hc_lock), ([], []), bits_lock)
            self.assertIn('head_checks_stale_main_lock=' + HEAD[:8], bits_lock)
            self.assertNotIn(fw.stale_main_rerun_key(HEAD, new_main), state['head_checks_stale_main_reruns'][REPO])

            # Start failure parks head-checks and does not mark stale_main_reruns succeeded.
            _, hc_fail, _, bits_fail = run_scan(row, state, NOW + 60, root=local, detached_rc=1)
            self.assertEqual(len(hc_fail), 1, bits_fail)
            self.assertTrue(any(b.startswith('head_checks_fail=' + HEAD[:8]) for b in bits_fail), bits_fail)
            self.assertNotIn(fw.stale_main_rerun_key(HEAD, new_main), state['head_checks_stale_main_reruns'][REPO])

    def test_current_main_or_missing_main_never_reruns(self):
        with tempfile.TemporaryDirectory() as td:
            _remote, _pusher, local, current_main = init_remote_and_clones(td)
            state = {'issue_scan_backlog_sweep_at': NOW + 300}

            # Checks: FAIL already ran against current origin/main -> no rerun.
            same_main_pr = self._failing_pr(HEAD, current_main, pr_num=23)
            _, hc_same, _, bits_same = run_scan(same_main_pr, state, NOW, root=local)
            self.assertEqual(hc_same, [], bits_same)

            # Checks: FAIL without main=<sha> -> no rerun.
            no_main_pr = self._failing_pr(HEAD, current_main, pr_num=24)
            no_main_pr['comments'][0]['body'] = 'Checks: FAIL head=%s\n\nResult: exit 1' % HEAD
            _, hc_none, _, bits_none = run_scan(no_main_pr, state, NOW, root=local)
            self.assertEqual(hc_none, [], bits_none)

    def test_stale_main_with_review_fail_or_newer_checks_pass_does_not_rerun(self):
        with tempfile.TemporaryDirectory() as td:
            _remote, pusher, local, old_main = init_remote_and_clones(td)
            push_remote_main(pusher, 'fix main-red')
            state = {'issue_scan_backlog_sweep_at': NOW + 300}

            # Newer Checks: PASS supersedes older Checks: FAIL -> no rerun.
            passed_pr = self._failing_pr(HEAD, old_main, pr_num=25)
            passed_pr['comments'].append({
                'body': 'Checks: PASS head=%s main=%s' % (HEAD, old_main),
                'createdAt': iso_at(NOW - 100),
            })
            _, hc_pass, _, bits_pass = run_scan(passed_pr, state, NOW, root=local)
            self.assertEqual(hc_pass, [], bits_pass)

            # Review: FAIL at head -> no stale-main head-checks rerun.
            review_fail_pr = self._failing_pr(HEAD, old_main, pr_num=26)
            review_fail_pr['comments'].append({
                'body': 'Review: FAIL head=%s model=opus' % HEAD,
                'createdAt': iso_at(NOW - 100),
            })
            _, hc_rev, _, bits_rev = run_scan(review_fail_pr, state, NOW, root=local)
            self.assertEqual(hc_rev, [], bits_rev)


class PassNotesAndTaggedVerdict3630(unittest.TestCase):
    def _pr_with_comments(self, comments):
        row = verified_pr(number=36, head=HEAD, verdict_at=NOW)
        row['comments'] = list(comments)
        return row

    def test_bare_note_with_body_and_second_note_counts_two(self):
        body = (
            'Verdict: PASS+NOTES head=%s verifier=ctx_v author=ctx_a agent=claude model=opus\n\n'
            'Note:\n'
            'foo text on next line\n'
            'Note: bar\n'
        ) % HEAD
        self.assertEqual(len(fw._pass_notes_unaddressed_lines(body)), 2)

        pr = self._pr_with_comments([
            {'body': body, 'createdAt': iso_at(NOW)},
            {'body': 'verified safe: first note checked', 'createdAt': iso_at(NOW + 10)},
        ])
        self.assertTrue(fw.pr_has_unaddressed_pass_notes(pr))
        pr['comments'].append({'body': 'verified safe: second note checked', 'createdAt': iso_at(NOW + 20)})
        self.assertFalse(fw.pr_has_unaddressed_pass_notes(pr))

    def test_bare_note_with_code_block_counts_one_and_matches_ship(self):
        lone_code = (
            'Verdict: PASS+NOTES head=%s verifier=ctx_v author=ctx_a agent=claude model=opus\n\n'
            'Note:\n'
            '```sh\n'
            'echo hi\n'
            '```\n'
        ) % HEAD
        self.assertEqual(len(fw._pass_notes_unaddressed_lines(lone_code)), 1)

        pr = self._pr_with_comments([
            {'body': lone_code, 'createdAt': iso_at(NOW)},
            {'body': 'verified safe: checked code block', 'createdAt': iso_at(NOW + 10)},
        ])
        self.assertFalse(fw.pr_has_unaddressed_pass_notes(pr))

        with_blank = (
            'Verdict: PASS+NOTES head=%s verifier=ctx_v author=ctx_a agent=claude model=opus\n\n'
            'Note: first\n\n'
            'Note:\n\n'
            '```sh\n'
            'echo check\n'
            '```\n'
        ) % HEAD
        self.assertEqual(len(fw._pass_notes_unaddressed_lines(with_blank)), 2)

        before_heading = (
            'Verdict: PASS+NOTES head=%s verifier=ctx_v author=ctx_a agent=claude model=opus\n\n'
            'Note: first\n\n'
            'Note:\n\n'
            '## Evidence\n'
            '```sh\n'
            'echo local-run\n'
            '```\n'
        ) % HEAD
        self.assertEqual(len(fw._pass_notes_unaddressed_lines(before_heading)), 1)

    def test_tagged_verdict_is_read_for_validity_and_open_pass_notes(self):
        tagged_pass = (
            'Verdict: PASS head=%s verifier=ctx_v author=ctx_a agent=claude model=opus '
            'same-family-different-model'
        ) % HEAD
        tagged_fail = (
            'Verdict: FAIL head=%s verifier=ctx_v author=ctx_a agent=claude model=opus '
            'same-family-different-model'
        ) % HEAD
        tagged_notes = (
            'Verdict: PASS+NOTES head=%s verifier=ctx_v author=ctx_a agent=claude model=opus '
            'same-family-different-model\n\n'
            'Notes:\n'
            '- open follow-up item\n'
        ) % HEAD

        self.assertTrue(fw.pr_verdict_valid_for_head(self._pr_with_comments([
            {'body': tagged_pass, 'createdAt': iso_at(NOW)},
        ])))
        self.assertFalse(fw.pr_verdict_valid_for_head(self._pr_with_comments([
            {'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a agent=claude model=opus' % HEAD, 'createdAt': iso_at(NOW - 30)},
            {'body': tagged_fail, 'createdAt': iso_at(NOW)},
        ])))
        self.assertTrue(fw.pr_has_unaddressed_pass_notes(self._pr_with_comments([
            {'body': tagged_notes, 'createdAt': iso_at(NOW)},
        ])))

    def test_verdict_with_other_trailing_text_is_not_read_as_qa_verdict(self):
        for suffix in (' role=secops-finops', ' extra-tag'):
            with self.subTest(suffix=suffix):
                line = (
                    'Verdict: PASS head=%s verifier=ctx_v author=ctx_a agent=claude model=opus%s'
                    % (HEAD, suffix)
                )
                self.assertFalse(fw.pr_verdict_valid_for_head(self._pr_with_comments([
                    {'body': line, 'createdAt': iso_at(NOW)},
                ])))
                fail_line = (
                    'Verdict: FAIL head=%s verifier=ctx_v author=ctx_a agent=claude model=opus%s'
                    % (HEAD, suffix)
                )
                self.assertTrue(fw.pr_verdict_valid_for_head(self._pr_with_comments([
                    {'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a agent=claude model=opus' % HEAD, 'createdAt': iso_at(NOW - 30)},
                    {'body': fail_line, 'createdAt': iso_at(NOW)},
                ])))


if __name__ == '__main__':
    unittest.main()
