#!/usr/bin/env bash
# The babysit fallback ships a PR whose Verdict PASS is at the head and 2 minutes old, once per head (#1679, #3304). Fakes only.
set -euo pipefail
# Keep fixture lines out of ~/.orca/logs/fleet-watch.log (#1864).
if [ -z "$(printf %s "${FLEET_WATCH_LOG_PATH:-}" | tr -d '[:space:]')" ]; then
  FLEET_WATCH_LOG_PATH="$(mktemp -d "${TMPDIR:-/tmp}/fleet-watch-test-log.XXXXXX")/fleet-watch-test.log"
  export FLEET_WATCH_LOG_PATH
  trap 'rm -rf "${FLEET_WATCH_LOG_PATH%/*}"' EXIT
fi
path_no_asdf=$(printf '%s\n' "${PATH//:/$'\n'}" | grep -v '/\.asdf/shims$' | paste -sd: -)
PYTHON=$(PATH="$path_no_asdf" type -P python3 2>/dev/null || true)
[ -x "$PYTHON" ] || PYTHON="$(ASDF_DATA_DIR="${ASDF_DATA_DIR:-$HOME/.asdf}" asdf which python3 2>/dev/null || true)"
[ -x "$PYTHON" ] || { echo "missing python3" >&2; exit 1; }
"$PYTHON" - "$(cd "$(dirname "$0")/.." && pwd)" <<'PY'
import importlib.util
import pathlib
import sys
import time
import unittest

root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location('fleet_watch', root / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

REPO = 'owner/app'
NOW = 1_700_000_000.0
HEAD = 'a' * 40
OLD = 'b' * 40


def stamp(seconds_ago):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(NOW - seconds_ago))


def pr(verdict_head, age):
    return {
        'number': 5, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'headRefName': 'b-5',
        'mergeable': 'MERGEABLE', 'labels': [],
        'statusCheckRollup': [{'name': 'c', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}],
        'comments': [{'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % verdict_head, 'createdAt': stamp(age)}],
    }


CONFIG = {
    'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't', 'host': 'local',
                   'agent': 'cursor', 'model': 'm', 'repo_roots': {REPO: '/tmp/app'}},
    'host_caps': {'local': 4},
    'work_order': None,  # off: auto ship, not the 12 / 18 / 18 defaults (#2695)
}


def scan(prs, state, code=0, reason=''):
    starts = []

    def start(command):
        starts.append(command)
        return fw.BabysitStartResult(code, reason)

    notices, log = fw.issue_scan_pass(
        CONFIG, state, NOW, [], list_issues=lambda _r: [], pr_fetch=lambda _r: prs,
        gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'reason': 'ok'},
        start_worker=start, start_detached=lambda _c: fw.BabysitStartResult(0))
    starts = [c for c in starts if any(str(p).endswith('ship.sh') for p in c)]
    return starts, notices, log


class AutoShip(unittest.TestCase):
    def test_pass_at_head_ships_after_two_minutes(self):
        starts, _n, log = scan([pr(HEAD, 121)], {})
        self.assertEqual(len(starts), 1)
        self.assertIn('ship_start=%s' % HEAD[:8], log)

    def test_a_real_verdict_line_with_agent_and_model_counts(self):
        row = pr(HEAD, 3600)
        row['comments'][0]['body'] += ' agent=claude model=claude-opus-5-5'
        starts, _n, _l = scan([row], {})
        self.assertEqual(len(starts), 1)
        self.assertEqual(fw.classify_open_pr(row), 'ready')

    def test_pass_younger_than_two_minutes_waits_for_the_verifier(self):
        state = {}
        starts, _n, _l = scan([pr(HEAD, 60)], state)
        self.assertEqual(starts, [])
        starts, _n, _l = scan([pr(HEAD, 121)], state)
        self.assertEqual(len(starts), 1)

    def test_pass_at_an_old_head_does_not_ship(self):
        starts, _n, _l = scan([pr(OLD, 3600)], {})
        self.assertEqual(starts, [])

    def test_ships_once_per_head(self):
        state = {}
        scan([pr(HEAD, 3600)], state)
        starts, _n, _l = scan([pr(HEAD, 3600)], state)
        self.assertEqual(starts, [])

    def test_refusal_is_reported_once_and_not_retried(self):
        state = {}
        _s, notices, _l = scan([pr(HEAD, 3600)], state, code=1, reason='ship: refused: Checks on main is red')
        self.assertEqual(sum('refused: Checks on main is red' in str(n) for n in notices), 1)
        starts, notices, _l = scan([pr(HEAD, 3600)], state, code=1, reason='ship: refused: Checks on main is red')
        self.assertEqual((starts, notices), ([], []))


class LowRiskFastShipAndHeadChecksDedup(unittest.TestCase):
    def _lr_pr(
        self,
        paths,
        *,
        head=HEAD,
        builder='Builder: agent=antigravity model=gemini-helium-high',
        review_model='opus',
        checks_pass=True,
        extra_comments=(),
        body_prefix='',
        number=42,
    ):
        comments = []
        if checks_pass:
            comments.append({'body': 'Checks: PASS head=%s main=%s' % (head, OLD), 'createdAt': stamp(300)})
        if review_model is not None:
            comments.append({'body': 'Review: PASS head=%s model=%s' % (head, review_model), 'createdAt': stamp(240)})
        comments.extend(extra_comments)
        return {
            'number': number,
            'state': 'OPEN',
            'isDraft': False,
            'headRefOid': head,
            'headRefName': 'b-%d' % number,
            'mergeable': 'MERGEABLE',
            'labels': [],
            'body': (body_prefix + '\n' if body_prefix else '') + builder + '\n\n## Verification\n$ true\nexit 0\n',
            'files': [{'path': p, 'additions': 3, 'deletions': 1} if isinstance(p, str) else p for p in paths],
            'statusCheckRollup': [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}],
            'comments': comments,
        }

    def test_copy_only_and_docs_only_fast_ship_and_skip_qa_verifier(self):
        for label, paths, size in (
            ('i18n copy-only', ['web/src/locales/zh-TW/common.json'], 'M'),
            ('docs-only', ['docs/guide.md', 'changelog.d/3331-fast.md'], 'M'),
            ('size:S copy-only', ['content/faq.json', 'notes/banner.txt'], 'S'),
        ):
            with self.subTest(case=label):
                row = self._lr_pr(paths)
                ok, reason = fw.low_risk_fast_ship(row, size=size)
                self.assertTrue(ok, (label, reason))
                self.assertIn('low_risk_fast_ship', reason)

        # End-to-end: babysit skips qa-sdet and issue_scan invokes ship.sh for locales copy-only PR.
        row = self._lr_pr(['web/src/locales/zh-TW/common.json'])
        self.assertEqual(fw.classify_open_pr(row, repo=REPO), 'ready')
        babysit_starts = []
        _notices, lines, bits = fw.babysit_pass(
            {
                **CONFIG,
                'babysit': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't', 'repo_roots': {REPO: '/tmp/app'}},
            },
            {},
            workers=[],
            pr_fetch=lambda _r: [row],
            start_worker=lambda cmd: (babysit_starts.append(cmd), fw.BabysitStartResult(0))[1],
            pick=lambda *_a, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
            owner_check=lambda *_a, **_kw: None,
            runner_fetch=lambda _r: {'runners': [{'status': 'online', 'labels': [{'name': 'review'}]}]},
            now=NOW,
        )
        self.assertEqual(babysit_starts, [], lines)
        self.assertTrue(any('low-risk-fast-ship' in l for l in lines), lines)
        self.assertIn('low_risk_fast_ship=42', bits)

        ship_starts, _n, scan_log = scan([row], {})
        self.assertEqual(len(ship_starts), 1, scan_log)
        self.assertIn('ship_start=%s' % HEAD[:8], scan_log)

    def test_low_risk_high_risk_path_allows_benign_lookalikes(self):
        for safe_path in (
            'docs/guide.md',
            'web/src/locales/en/common.json',
            'web/src/app/products/page.tsx',
            'src/lib/urls.ts',
        ):
            with self.subTest(path=safe_path):
                self.assertFalse(fw.low_risk_high_risk_path(safe_path), safe_path)

    def test_fail_closed_rejects_high_risk_same_family_and_blockers(self):
        high_risk = [
            'src/lib/auth/session.ts',
            'src/lib/authService.ts',
            'src/app/sign-in/page.tsx',
            'src/lib/signIn.ts',
            'src/lib/multitenant/scope.ts',
            'src/lib/oauth2/client.ts',
            'src/lib/signup/create.ts',
            'src/lib/passkeys/list.ts',
            'src/lib/password/reset.ts',
            'src/lib/otp/send.ts',
            'src/lib/payments/charge.ts',
            'src/lib/refunds/process.ts',
            'src/lib/invoices/create.ts',
            'src/lib/payouts/send.ts',
            'src/lib/processRefund.ts',
            'src/lib/sessions/store.ts',
            'src/lib/tokens/verify.ts',
            'src/lib/tenants/isolation.ts',
            'web/src/app/api/orders/route.ts',
            'prisma/schema.prisma',
            'prisma/migrations/001/migration.sql',
            'deploy/prod.sh',
            'ios/App/Main.swift',
            'web/src/locales/en/auth.json',
            'web/src/locales/en/sign-in.json',
            'web/src/locales/en/invoices.json',
            'web/src/locales/en/refunds.json',
            'docs/intent/2026-12-30-foo/intent.md',
            'CLAUDE.md',
            'web/src/app/page.tsx',
        ]
        for path in high_risk:
            with self.subTest(path=path):
                row = self._lr_pr(['web/src/locales/en/common.json', path], body_prefix='Closes #7')
                ok, _why = fw.low_risk_fast_ship(row, size='S')
                self.assertFalse(ok, path)
                self.assertEqual(
                    fw.small_lane_no_verifier(
                        REPO, row,
                        labels_of=lambda *_: ['size:S'],
                        issue_of=lambda *_: (['size:S'], 'plain issue'),
                    ),
                    '' if path != 'web/src/app/page.tsx' else 'size-s',
                    path,
                )
                row_m = self._lr_pr(['web/src/locales/en/common.json', path])
                self.assertEqual(fw.classify_open_pr(row_m, repo=REPO), 'waiting', path)

        # Rename away from a high-risk path still fails closed.
        renamed = self._lr_pr([{'path': 'docs/note.md', 'previous_filename': 'src/lib/auth/login.ts'}])
        self.assertFalse(fw.low_risk_fast_ship(renamed, size='S')[0])

        # Same-family review, model=none, missing Checks: PASS, uncovered Review: FAIL, and unresolved thread fail closed.
        same_family = self._lr_pr(
            ['docs/guide.md'],
            builder='Builder: agent=claude model=sonnet',
            review_model='opus',
        )
        self.assertFalse(fw.low_risk_fast_ship(same_family)[0])

        no_checks = self._lr_pr(['web/src/locales/en.json'], checks_pass=False)
        self.assertFalse(fw.low_risk_fast_ship(no_checks)[0])

        model_none = self._lr_pr(['web/src/locales/en.json'], review_model='none')
        self.assertFalse(fw.low_risk_fast_ship(model_none)[0])

        uncovered_fail = self._lr_pr(
            ['web/src/locales/en.json'],
            extra_comments=[{'body': 'Review: FAIL head=%s model=grok-4.7' % HEAD, 'createdAt': stamp(260)}],
        )
        self.assertFalse(fw.low_risk_fast_ship(uncovered_fail)[0])

        unresolved_thread = self._lr_pr(['web/src/locales/en.json'])
        unresolved_thread['reviewThreads'] = [{'isResolved': False}]
        self.assertFalse(fw.low_risk_fast_ship(unresolved_thread)[0])

    def test_duplicate_head_checks_suppressed_on_repeated_passes_for_same_head(self):
        import os
        import tempfile

        unchecked_pr = {
            'number': 77,
            'state': 'OPEN',
            'isDraft': False,
            'headRefOid': HEAD,
            'headRefName': 'b-77',
            'mergeable': 'MERGEABLE',
            'labels': [],
            'statusCheckRollup': [],
            'comments': [],
            'body': 'Builder: agent=antigravity model=gemini-helium-high',
            'files': [{'path': 'web/src/locales/en.json', 'additions': 1, 'deletions': 1}],
        }
        state = {}
        detached = []

        def run_once(row, now_ts):
            return fw.issue_scan_pass(
                CONFIG,
                state,
                now_ts,
                [],
                list_issues=lambda _r: [],
                pr_fetch=lambda _r: [row],
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'reason': 'ok'},
                start_worker=lambda _c: fw.BabysitStartResult(0),
                start_detached=lambda cmd, **_kw: (detached.append(cmd), fw.BabysitStartResult(0))[1],
                checks_lock_live=lambda _r: False,
            )

        # Pass 1 dispatches head-checks once for HEAD.
        _n1, log1 = run_once(unchecked_pr, NOW)
        self.assertEqual(len(detached), 1, log1)
        self.assertIn('head_checks_start=%s' % HEAD[:8], log1)

        # Pass 2 on the exact same HEAD suppresses duplicate launch.
        _n2, log2 = run_once(unchecked_pr, NOW + 120)
        self.assertEqual(len(detached), 1, log2)
        self.assertIn('head_checks_dedup=%s:already_dispatched' % HEAD[:8], log2)

        # A PR that already has Checks: PASS at HEAD never launches head-checks.
        passed_pr = dict(unchecked_pr, comments=[{'body': 'Checks: PASS head=%s main=%s' % (HEAD, OLD), 'createdAt': stamp(10)}])
        self.assertEqual(fw.head_checks_duplicate_suppressed({}, REPO, passed_pr, NOW), (True, 'checks_pass_exists'))
        _n3, log3 = run_once(passed_pr, NOW + 180)
        self.assertEqual(len(detached), 1, log3)

        # Active per-(PR, head) lock suppresses dispatch even with fresh state.
        with tempfile.TemporaryDirectory() as td:
            lock_dir = pathlib.Path(td) / ('_checks-pr77-%s.lock' % HEAD[:12])
            lock_dir.mkdir()
            (lock_dir / 'pid').write_text(str(os.getpid()))
            orig_ws = fw._repo_checks_workspace
            fw._repo_checks_workspace = lambda _r: td
            try:
                self.assertEqual(
                    fw.head_checks_duplicate_suppressed({}, REPO, unchecked_pr, NOW, root='/tmp/app'),
                    (True, 'in_flight_lock'),
                )
            finally:
                fw._repo_checks_workspace = orig_ws

        # A new head SHA on the same PR is dispatched normally.
        new_head = 'c' * 40
        moved_pr = dict(unchecked_pr, headRefOid=new_head)
        _n4, log4 = run_once(moved_pr, NOW + 240)
        self.assertEqual(len(detached), 2, log4)
        self.assertIn('head_checks_start=%s' % new_head[:8], log4)


if __name__ == '__main__':
    unittest.main(argv=['x'], verbosity=1)
PY
