"""Unit tests for script/tune-worker-budgets.py (#3491): one-way downward budget ratchet."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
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
    import time
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(epoch))


def _merged_pr(number, size, build_m, review_m, verify_m, merge_m, *, draft=False, base_epoch=1_800_000_000):
    t_created = base_epoch + number * 60
    t_checks = t_created + int(build_m * 60)
    t_review = t_checks + int(review_m * 60)
    t_verdict = t_review + int(verify_m * 60)
    t_merged = t_verdict + int(merge_m * 60)
    labels = [{'name': 'size:' + size}] if size else []
    return {
        'number': number,
        'isDraft': draft,
        'createdAt': _iso(t_created),
        'mergedAt': _iso(t_merged),
        'labels': labels,
        'comments': [
            {'body': 'Checks: PASS head=%040d' % number, 'createdAt': _iso(t_checks)},
            {'body': 'Review: PASS head=%040d model=opus' % number, 'createdAt': _iso(t_review)},
            {'body': 'Verdict: PASS head=%040d agent=antigravity model=neon' % number, 'createdAt': _iso(t_verdict)},
        ],
        'statusCheckRollup': [],
    }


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
        # Existing config is already tighter than defaults; noisy samples must keep it unchanged too.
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
    def test_pr_list_skips_parked_drafts_over_240_minutes(self):
        # 22 fast M PRs + 5 parked PRs over 240 min + 3 drafts -> parked/drafts must be skipped.
        prs = [_merged_pr(i, 'M', build_m=9, review_m=2, verify_m=5, merge_m=1) for i in range(1, 23)]
        prs += [_merged_pr(100 + i, 'M', build_m=300, review_m=50, verify_m=60, merge_m=30) for i in range(5)]
        prs += [_merged_pr(200 + i, 'M', build_m=1, review_m=1, verify_m=1, merge_m=1, draft=True) for i in range(3)]
        samples, meta = tune.extract_samples(prs)
        self.assertEqual(meta['prs_used'], 22)
        self.assertEqual(meta['prs_skipped'], 8)
        result = tune.tune_budgets(samples)
        m = result['report']['stage_budgets']['M']
        # build p75=9 -> ceil(10.35)=11 (<15), review p75=2 -> ceil(2.3)=3 (<4), verify p75=5 -> ceil(5.75)=6 (<8),
        # merge p75=1 -> ceil(1.15)=2 (==2), total p75=17 -> ceil(19.55)=20 (<28)
        self.assertEqual(m['Build']['proposed'], 11)
        self.assertEqual(m['Review']['proposed'], 3)
        self.assertEqual(m['Verify']['proposed'], 6)
        self.assertEqual(m['Merge']['proposed'], 2)
        self.assertEqual(m['Total']['proposed'], 20)

    def test_apply_updates_config_atomically_and_skips_noop_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg_path = root / 'fleet-watch.json'
            input_path = root / 'samples.json'
            original = {
                'local_host': 'primary',
                'worker_stall': {'label_repo': 'o/r', 'stall_idle_seconds': 900},
                'stage_budgets': {'L': {'Build': 25}},
            }
            cfg_path.write_text(json.dumps(original, indent=2) + '\n', encoding='utf-8')
            # First run: insufficient samples -> no rewrite.
            input_path.write_text(json.dumps({'stall_idle_minutes': [10] * 10}), encoding='utf-8')
            before_mtime = cfg_path.stat().st_mtime_ns
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = tune.main(['--input', str(input_path), '--apply', str(cfg_path), '--json'])
            self.assertEqual(rc, 0)
            parsed = json.loads(out.getvalue())
            self.assertFalse(parsed['applied'])
            self.assertEqual(cfg_path.stat().st_mtime_ns, before_mtime)

            # Second run: 25 samples tighten Build, stall nudge, and stall_idle_seconds atomically.
            payload = {
                'stage_budgets': {'L': {'Build': [12.0] * 25, 'Review': [10.0] * 25}},
                'stall_budgets': {'L': {'nudge_minutes': [9.0] * 25}},
                'stall_idle_minutes': [10.0] * 25,
            }
            input_path.write_text(json.dumps(payload), encoding='utf-8')
            out2 = io.StringIO()
            with contextlib.redirect_stdout(out2):
                rc2 = tune.main(['--input', str(input_path), '--apply', str(cfg_path), '--json'])
            self.assertEqual(rc2, 0)
            parsed2 = json.loads(out2.getvalue())
            self.assertTrue(parsed2['applied'])
            saved = json.loads(cfg_path.read_text(encoding='utf-8'))
            self.assertEqual(saved['local_host'], 'primary')
            self.assertEqual(saved['worker_stall']['label_repo'], 'o/r')
            # ceil(12 * 1.15) = 14 (< 25); Review stays untouched (slow samples never loosen)
            self.assertEqual(saved['stage_budgets']['L']['Build'], 14)
            self.assertNotIn('Review', saved['stage_budgets']['L'])
            # ceil(9 * 1.15) = 11 (< 15)
            self.assertEqual(saved['worker_stall']['budgets']['L']['nudge_minutes'], 11)
            # ceil(10 * 1.15) = 12 (< 15) -> 720s
            self.assertEqual(saved['worker_stall']['stall_idle_seconds'], 720)
            # No temp files left behind.
            self.assertEqual(sorted(p.name for p in root.iterdir()), ['fleet-watch.json', 'samples.json'])

    def test_cli_repo_fetches_via_gh_and_reports_errors(self):
        prs = [_merged_pr(i, 'S', build_m=6, review_m=1.5, verify_m=4, merge_m=1) for i in range(1, 23)]
        ok_proc = subprocess.CompletedProcess(['gh'], 0, stdout=json.dumps(prs), stderr='')
        out = io.StringIO()
        with patch.object(tune.subprocess, 'run', return_value=ok_proc), contextlib.redirect_stdout(out):
            rc = tune.main(['--repo', 'owner/repo', '--limit', '50', '--json'])
        self.assertEqual(rc, 0)
        data = json.loads(out.getvalue())
        self.assertEqual(data['meta']['prs_used'], 22)
        self.assertEqual(data['report']['stage_budgets']['S']['Build']['proposed'], 8)
        self.assertEqual(data['report']['stage_budgets']['S']['Review']['proposed'], 2)

        fail_proc = subprocess.CompletedProcess(['gh'], 1, stdout='', stderr='auth error')
        err = io.StringIO()
        with patch.object(tune.subprocess, 'run', return_value=fail_proc), contextlib.redirect_stderr(err):
            rc_fail = tune.main(['--repo', 'owner/repo'])
        self.assertEqual(rc_fail, 1)
        self.assertIn('gh pr list failed', err.getvalue())


if __name__ == '__main__':
    unittest.main()
