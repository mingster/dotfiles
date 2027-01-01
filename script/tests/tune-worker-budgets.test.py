"""Unit tests for script/tune-worker-budgets.py (#3491): one-way downward budget ratchet."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPT_DIR = Path(__file__).resolve().parent.parent


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_DIR / filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


tune = _load('tune_worker_budgets', 'tune-worker-budgets.py')
fw = _load('fleet_watch_for_tune_test', 'fleet-watch.py')


def _iso(epoch):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(epoch))


def _merged_pr(
    number,
    *,
    issue_number=None,
    closing_issue_size=None,
    coding_m=0.0,
    build_after_pr_m=3.0,
    review_m=2.0,
    verify_m=5.0,
    merge_m=1.0,
    include_verdict=True,
    include_started_at=True,
    draft=False,
    base_epoch=1_800_000_000,
):
    """Build a realistic merged PR where size lives on the closing issue and coding happens before PR creation."""
    issue_no = issue_number if issue_number is not None else 1000 + number
    t_dispatch = base_epoch + number * 60
    t_created = t_dispatch + int(coding_m * 60)
    t_checks = t_created + int(build_after_pr_m * 60)
    t_review = t_checks + int(review_m * 60)
    t_verdict = t_review + int(verify_m * 60)
    t_merged = (t_verdict if include_verdict else t_review) + int(merge_m * 60)
    comments = [
        {'body': 'Checks: PASS head=%040d' % number, 'createdAt': _iso(t_checks)},
        {'body': 'Review: PASS head=%040d model=opus' % number, 'createdAt': _iso(t_review)},
    ]
    if include_verdict:
        comments.append({'body': 'Verdict: PASS head=%040d agent=antigravity model=neon' % number, 'createdAt': _iso(t_verdict)})
    closing_ref = {'number': issue_no}
    if closing_issue_size is not None:
        closing_ref['labels'] = [{'name': 'size:' + closing_issue_size}] if closing_issue_size else []
    pr = {
        'number': number,
        'body': 'Closes #%d\n' % issue_no,
        'isDraft': draft,
        'createdAt': _iso(t_created),
        'mergedAt': _iso(t_merged),
        'labels': [],  # real PRs carry no size label; size belongs on the closing issue
        'closingIssuesReferences': [closing_ref],
        'comments': comments,
        'statusCheckRollup': [],
    }
    if include_started_at:
        pr['startedAt'] = _iso(t_dispatch)
    return pr


class TuneDefaultsParity(unittest.TestCase):
    def test_defaults_match_fleet_watch_constants(self):
        self.assertEqual(tune.DEFAULT_STAGE_BUDGETS, fw.STAGE_BUDGET_MINUTES)
        self.assertEqual(tune.DEFAULT_STALL_BUDGETS, fw.STALL_BUDGET_MINUTES)
        self.assertEqual(tune.DEFAULT_STALL_IDLE_MINUTES, fw.STALL_IDLE_LIMIT_DEFAULT // 60)
        self.assertEqual(fw.STALL_IDLE_LIMIT_DEFAULT, 15 * 60)


class RatchetMathAndRules(unittest.TestCase):
    def test_percentiles_and_downward_ratchet_formula(self):
        # 20 samples: 1..20 -> p50=10.5, p75=15.25, p90=18.1 -> ceil(15.25 * 1.15) = ceil(17.5375) = 18
        samples = list(range(1, 21))
        res = tune.ratchet_threshold(current=25, samples=samples, floor=8)
        self.assertEqual(res['n'], 20)
        self.assertAlmostEqual(res['p50'], 10.5, places=2)
        self.assertAlmostEqual(res['p75'], 15.25, places=2)
        self.assertAlmostEqual(res['p90'], 18.1, places=2)
        self.assertEqual(res['proposed'], 18)
        self.assertTrue(res['changed'])
        self.assertEqual(res['reason'], 'ratcheted')

    def test_negative_below_minimum_sample_count_makes_no_changes(self):
        fast_19 = [1.0] * 19
        payload = {
            'stage_budgets': {'S': {'Build': fast_19, 'Review': fast_19, 'Verify': fast_19, 'Merge': fast_19, 'Total': fast_19}},
            'stall_budgets': {'S': {'nudge_minutes': fast_19, 'urgent_minutes': fast_19, 'runtime_minutes': fast_19}},
            'stall_idle_minutes': fast_19,
        }
        samples, _meta = tune.extract_samples(payload)
        result = tune.tune_budgets(samples)
        self.assertEqual(result['changes'], [])
        self.assertEqual(result['report']['stage_budgets']['S']['Build']['reason'], 'insufficient_samples')
        self.assertEqual(result['report']['stage_budgets']['S']['Build']['proposed'], 10)
        self.assertEqual(result['report']['stall_idle_minutes']['reason'], 'insufficient_samples')
        self.assertEqual(result['report']['stall_idle_minutes']['proposed'], 15)

    def test_negative_noisy_slower_samples_never_loosen_current(self):
        slow = [40.0] * 25
        payload = {
            'stage_budgets': {
                'S': {'Build': slow, 'Review': slow, 'Verify': slow, 'Merge': slow, 'Total': slow},
                'M': {'Build': slow, 'Review': slow, 'Verify': slow, 'Merge': slow, 'Total': slow},
                'L': {'Build': slow, 'Review': slow, 'Verify': slow, 'Merge': slow, 'Total': slow},
            },
            'stall_budgets': {
                'S': {'nudge_minutes': slow, 'urgent_minutes': slow, 'runtime_minutes': slow},
                'verifier': {'nudge_minutes': slow, 'urgent_minutes': slow, 'runtime_minutes': slow},
            },
            'stall_idle_minutes': slow,
        }
        cfg = {
            'stage_budgets': {'S': {'Build': 9, 'Review': 2}},
            'worker_stall': {'stall_idle_seconds': 12 * 60, 'budgets': {'S': {'nudge_minutes': 5}}},
        }
        samples, _meta = tune.extract_samples(payload)
        result = tune.tune_budgets(samples, config=cfg)
        self.assertEqual(result['changes'], [])
        self.assertEqual(result['report']['stage_budgets']['S']['Build']['proposed'], 9)
        self.assertEqual(result['report']['stage_budgets']['S']['Review']['proposed'], 2)
        self.assertEqual(result['report']['stall_budgets']['S']['nudge_minutes']['proposed'], 5)
        self.assertEqual(result['report']['stall_idle_minutes']['proposed'], 12)

    def test_negative_disabled_stall_idle_zero_is_never_re_enabled(self):
        cfg = {'worker_stall': {'stall_idle_seconds': 0}}
        samples, _meta = tune.extract_samples({'stall_idle_minutes': [10.0] * 25})
        result = tune.tune_budgets(samples, config=cfg)
        self.assertEqual(result['changes'], [])
        self.assertEqual(result['report']['stall_idle_minutes']['current'], 0)
        self.assertEqual(result['report']['stall_idle_minutes']['proposed'], 0)

    def test_negative_very_fast_samples_clamp_at_hard_safety_floors(self):
        tiny = [0.2] * 25
        payload = {
            'stage_budgets': {
                'L': {'Build': tiny, 'Review': tiny, 'Verify': tiny, 'Merge': tiny, 'Total': tiny},
                'M': {'Build': tiny, 'Review': tiny, 'Verify': tiny, 'Merge': tiny, 'Total': tiny},
                'S': {'Build': tiny, 'Review': tiny, 'Verify': tiny, 'Merge': tiny, 'Total': tiny},
            },
            'stall_budgets': {
                'S': {'nudge_minutes': tiny, 'urgent_minutes': tiny, 'runtime_minutes': tiny},
                'M': {'nudge_minutes': tiny, 'urgent_minutes': tiny, 'runtime_minutes': tiny},
                'L': {'nudge_minutes': tiny, 'urgent_minutes': tiny, 'runtime_minutes': tiny},
                'verifier': {'nudge_minutes': tiny, 'urgent_minutes': tiny, 'runtime_minutes': tiny},
            },
            'stall_idle_minutes': tiny,
        }
        samples, _meta = tune.extract_samples(payload)
        result = tune.tune_budgets(samples)
        for size in ('S', 'M', 'L'):
            row = result['report']['stage_budgets'][size]
            self.assertEqual(row['Build']['proposed'], 8)
            self.assertEqual(row['Review']['proposed'], 2)
            self.assertEqual(row['Verify']['proposed'], 5)
            self.assertEqual(row['Merge']['proposed'], 2)
            self.assertEqual(row['Total']['proposed'], 17)
        for cls in ('S', 'M', 'L', 'verifier'):
            row = result['report']['stall_budgets'][cls]
            self.assertEqual(row['nudge_minutes']['proposed'], 5)
            self.assertEqual(row['urgent_minutes']['proposed'], 8)
            self.assertEqual(row['runtime_minutes']['proposed'], 15)
        self.assertEqual(result['report']['stall_idle_minutes']['proposed'], 10)


class PrExtractionAndCli(unittest.TestCase):
    def test_build_and_total_include_pre_pr_coding_time_and_skip_without_dispatch_start(self):
        # Blocker 1 regression: builder coded 15m before PR opened, then 3m to green checks -> Build is 18m, not 3m.
        # Without dispatch start (no startedAt and no durations log), Build and Total MUST NOT be measured from createdAt.
        prs_no_dispatch = [
            _merged_pr(i, closing_issue_size='M', coding_m=15, build_after_pr_m=3, review_m=2, verify_m=5, merge_m=1,
                       include_started_at=False)
            for i in range(1, 25)
        ]
        samples, meta = tune.extract_samples(prs_no_dispatch)
        self.assertEqual(meta['build_total_skipped_no_dispatch'], 24)
        self.assertEqual(samples['stage_budgets']['M']['Build'], [])
        self.assertEqual(samples['stage_budgets']['M']['Total'], [])
        # Review/Verify/Merge still come accurately from PR receipts.
        self.assertEqual(len(samples['stage_budgets']['M']['Review']), 24)
        self.assertEqual(len(samples['stage_budgets']['M']['Verify']), 24)
        self.assertEqual(len(samples['stage_budgets']['M']['Merge']), 24)
        result = tune.tune_budgets(samples)
        self.assertEqual(result['report']['stage_budgets']['M']['Build']['proposed'], 15)
        self.assertEqual(result['report']['stage_budgets']['M']['Total']['proposed'], 28)

        # With worker-durations.jsonl providing dispatch starts, Build = 15 + 3 = 18m (>15m default -> never tightens to 8!).
        with tempfile.TemporaryDirectory() as tmp:
            dur_log = Path(tmp) / 'worker-durations.jsonl'
            rows = []
            for i in range(1, 25):
                t_dispatch = 1_800_000_000 + i * 60
                rows.append(json.dumps({
                    'event': 'start', 'dispatch': 'disp_%d' % i, 'at': t_dispatch,
                    'title': '#%d|fullstack-dev' % (1000 + i),
                }))
            dur_log.write_text('\n'.join(rows) + '\n', encoding='utf-8')
            started_rows = tune.read_durations_log(dur_log)
            samples2, meta2 = tune.extract_samples(prs_no_dispatch, started_rows=started_rows)
        self.assertEqual(meta2['build_total_skipped_no_dispatch'], 0)
        self.assertEqual(samples2['stage_budgets']['M']['Build'][0], 18.0)
        self.assertEqual(samples2['stage_budgets']['M']['Total'][0], 26.0)
        result2 = tune.tune_budgets(samples2)
        # ceil(18 * 1.15) = 21 > 15 -> Build stays at 15 (never falsely drops to 8!).
        self.assertEqual(result2['report']['stage_budgets']['M']['Build']['proposed'], 15)
        self.assertEqual(result2['report']['stage_budgets']['M']['Total']['proposed'], 28)

    def test_size_comes_from_closing_issue_labels_never_misclassifying_s_as_m(self):
        # Blocker 2 regression: 25 PRs with empty PR labels that close size:S issues must land in S, NOT M.
        prs = [
            _merged_pr(i, closing_issue_size=None, coding_m=4, build_after_pr_m=2, review_m=1.5, verify_m=4, merge_m=1)
            for i in range(1, 26)
        ]
        # Without closing issue labels fetched, PRs with closing issues must be skipped (unknown size), NEVER counted as M.
        samples_unfetched, meta_unfetched = tune.extract_samples(prs)
        self.assertEqual(meta_unfetched['prs_skipped_unknown_size'], 25)
        self.assertEqual(samples_unfetched['stage_budgets']['M']['Review'], [])
        self.assertEqual(samples_unfetched['stage_budgets']['S']['Review'], [])

        # With closing issue labels resolved (as --repo does via GraphQL), all 25 land in S and M stays untouched.
        issue_labels = {1000 + i: ['size:S'] for i in range(1, 26)}
        samples, meta = tune.extract_samples(prs, issue_labels=issue_labels)
        self.assertEqual(meta['prs_used'], 25)
        self.assertEqual(meta['prs_skipped_unknown_size'], 0)
        self.assertEqual(len(samples['stage_budgets']['S']['Build']), 25)
        self.assertEqual(samples['stage_budgets']['M']['Build'], [])
        result = tune.tune_budgets(samples)
        self.assertEqual(result['report']['stage_budgets']['S']['Build']['proposed'], 8)
        self.assertEqual(result['report']['stage_budgets']['S']['Review']['proposed'], 2)
        self.assertEqual(result['report']['stage_budgets']['M']['Build']['proposed'], 15)

    def test_merge_stage_omitted_when_verdict_is_absent(self):
        # Note fix: verifier-skipped lanes (no Verdict PASS) must not count Review->Merge as Merge time.
        prs = [
            _merged_pr(i, closing_issue_size='S', coding_m=4, build_after_pr_m=2, review_m=1.5,
                       merge_m=1.0, include_verdict=False)
            for i in range(1, 23)
        ]
        samples, _meta = tune.extract_samples(prs)
        self.assertEqual(samples['stage_budgets']['S']['Merge'], [])
        self.assertEqual(samples['stage_budgets']['S']['Verify'], [])
        self.assertEqual(len(samples['stage_budgets']['S']['Review']), 22)

    def test_pr_list_skips_parked_drafts_over_240_minutes(self):
        prs = [_merged_pr(i, closing_issue_size='M', coding_m=6, build_after_pr_m=3, review_m=2, verify_m=5, merge_m=1)
               for i in range(1, 23)]
        prs += [_merged_pr(100 + i, closing_issue_size='M', coding_m=200, build_after_pr_m=100, review_m=50, verify_m=60, merge_m=30)
                for i in range(5)]
        prs += [_merged_pr(200 + i, closing_issue_size='M', coding_m=1, build_after_pr_m=1, review_m=1, verify_m=1, merge_m=1, draft=True)
                for i in range(3)]
        samples, meta = tune.extract_samples(prs)
        self.assertEqual(meta['prs_used'], 22)
        self.assertEqual(meta['prs_skipped'], 8)
        result = tune.tune_budgets(samples)
        m = result['report']['stage_budgets']['M']
        self.assertEqual(m['Build']['proposed'], 11)
        self.assertEqual(m['Review']['proposed'], 3)
        self.assertEqual(m['Verify']['proposed'], 6)
        self.assertEqual(m['Merge']['proposed'], 2)
        self.assertEqual(m['Total']['proposed'], 20)

    def test_apply_updates_config_atomically_preserves_symlink_and_skips_noop_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            real_cfg = root / 'real-fleet-watch.json'
            cfg_link = root / 'fleet-watch.json'
            input_path = root / 'samples.json'
            original = {
                'local_host': 'primary',
                'worker_stall': {'label_repo': 'o/r', 'stall_idle_seconds': 900},
                'stage_budgets': {'L': {'Build': 25}},
            }
            real_cfg.write_text(json.dumps(original, indent=2) + '\n', encoding='utf-8')
            cfg_link.symlink_to(real_cfg)

            # First run: insufficient samples -> no rewrite.
            input_path.write_text(json.dumps({'stall_idle_minutes': [10] * 10}), encoding='utf-8')
            before_mtime = real_cfg.stat().st_mtime_ns
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = tune.main(['--input', str(input_path), '--apply', str(cfg_link), '--json'])
            self.assertEqual(rc, 0)
            self.assertFalse(json.loads(out.getvalue())['applied'])
            self.assertEqual(real_cfg.stat().st_mtime_ns, before_mtime)

            # Second run: 25 samples tighten Build, stall nudge, and stall_idle_seconds atomically via symlink target.
            payload = {
                'stage_budgets': {'L': {'Build': [12.0] * 25, 'Review': [10.0] * 25}},
                'stall_budgets': {'L': {'nudge_minutes': [9.0] * 25}},
                'stall_idle_minutes': [10.0] * 25,
            }
            input_path.write_text(json.dumps(payload), encoding='utf-8')
            out2 = io.StringIO()
            with contextlib.redirect_stdout(out2):
                rc2 = tune.main(['--input', str(input_path), '--apply', str(cfg_link), '--json'])
            self.assertEqual(rc2, 0)
            self.assertTrue(json.loads(out2.getvalue())['applied'])
            self.assertTrue(cfg_link.is_symlink(), 'symlink must be preserved, not replaced by a regular file')
            saved = json.loads(real_cfg.read_text(encoding='utf-8'))
            self.assertEqual(saved['local_host'], 'primary')
            self.assertEqual(saved['worker_stall']['label_repo'], 'o/r')
            self.assertEqual(saved['stage_budgets']['L']['Build'], 14)
            self.assertNotIn('Review', saved['stage_budgets']['L'])
            self.assertEqual(saved['worker_stall']['budgets']['L']['nudge_minutes'], 11)
            self.assertEqual(saved['worker_stall']['stall_idle_seconds'], 720)
            self.assertEqual(sorted(p.name for p in root.iterdir()), ['fleet-watch.json', 'real-fleet-watch.json', 'samples.json'])

    def test_cli_repo_fetches_prs_and_closing_issue_labels_and_handles_timeouts(self):
        prs = [
            _merged_pr(i, closing_issue_size=None, coding_m=4, build_after_pr_m=2, review_m=1.5, verify_m=4, merge_m=1,
                       include_started_at=False)
            for i in range(1, 23)
        ]
        graphql_repo = {
            'i%d' % (1000 + i): {'labels': {'nodes': [{'name': 'size:S'}]}}
            for i in range(1, 23)
        }

        def fake_run(cmd, **_kw):
            if cmd[:3] == ['gh', 'pr', 'list']:
                return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(prs), stderr='')
            if cmd[:3] == ['gh', 'api', 'graphql']:
                return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps({'data': {'repository': graphql_repo}}), stderr='')
            raise AssertionError('unexpected command: %r' % (cmd,))

        out = io.StringIO()
        with patch.object(tune.subprocess, 'run', side_effect=fake_run), contextlib.redirect_stdout(out):
            rc = tune.main(['--repo', 'owner/repo', '--limit', '50', '--json'])
        self.assertEqual(rc, 0)
        data = json.loads(out.getvalue())
        self.assertEqual(data['meta']['prs_used'], 22)
        self.assertEqual(data['meta']['prs_skipped_unknown_size'], 0)
        self.assertEqual(data['meta']['build_total_skipped_no_dispatch'], 22)
        # S Review tightened from 3 -> 2; S Build untouched (no durations log); M untouched.
        self.assertEqual(data['report']['stage_budgets']['S']['Review']['proposed'], 2)
        self.assertEqual(data['report']['stage_budgets']['S']['Build']['proposed'], 10)
        self.assertEqual(data['report']['stage_budgets']['M']['Review']['proposed'], 4)

        # TimeoutExpired must return exit 1 with a short error, never an unhandled traceback.
        err = io.StringIO()
        with patch.object(tune.subprocess, 'run', side_effect=subprocess.TimeoutExpired(['gh'], 60)), \
                contextlib.redirect_stderr(err):
            rc_timeout = tune.main(['--repo', 'owner/repo'])
        self.assertEqual(rc_timeout, 1)
        self.assertIn('gh pr list failed', err.getvalue())


if __name__ == '__main__':
    unittest.main()
