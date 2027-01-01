"""Unit tests for script/tune-worker-budgets.py (#3491): one-way downward budget ratchet."""
import contextlib
import importlib.util
import io
import json
import os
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


def _head_sha(seed):
    return '%040x' % seed


def _merged_pr(
    number,
    *,
    issue_number=None,
    coding_m=15.0,
    build_after_pr_m=3.0,
    review_m=2.0,
    verify_m=5.0,
    merge_m=1.0,
    include_verdict=True,
    rework_from_head=None,
    draft=False,
    base_epoch=1_800_000_000,
    start_offset_m=None,
):
    """Build (pr_dict, start_row) matching a real PR: Closes #N body, headRefOid named by receipts,
    no size label on the PR, and a worker-durations.jsonl start row."""
    issue_no = issue_number if issue_number is not None else 1000 + number
    head = _head_sha(number)
    t_dispatch = base_epoch + number * 60
    t_created = t_dispatch + int(coding_m * 60)
    t_checks = t_created + int(build_after_pr_m * 60)
    t_review = t_checks + int(review_m * 60)
    t_verdict = t_review + int(verify_m * 60)
    t_merged = (t_verdict if include_verdict else t_review) + int(merge_m * 60)
    comments = []
    if rework_from_head:
        comments.append({
            'body': 'Review: FAIL head=%s model=opus' % rework_from_head,
            'createdAt': _iso(t_created + 30),
        })
    comments.extend([
        {'body': 'Checks: PASS head=%s' % head, 'createdAt': _iso(t_checks)},
        {'body': 'Review: PASS head=%s model=opus' % head, 'createdAt': _iso(t_review)},
    ])
    if include_verdict:
        comments.append({
            'body': 'Verdict: PASS head=%s agent=antigravity model=neon' % head,
            'createdAt': _iso(t_verdict),
        })
    pr = {
        'number': number,
        'body': 'Closes #%d\n' % issue_no,
        'headRefOid': head,
        'isDraft': draft,
        'createdAt': _iso(t_created),
        'mergedAt': _iso(t_merged),
        'labels': [],
        'comments': comments,
        'statusCheckRollup': [],
    }
    start_at = t_created + int(start_offset_m * 60) if start_offset_m is not None else t_dispatch
    start_row = {
        'event': 'start',
        'dispatch': 'disp_%d' % number,
        'at': start_at,
        'title': '#%d|fullstack-dev' % issue_no,
    }
    return pr, start_row


def _write_starts_log(path, rows):
    path.write_text(''.join(json.dumps(r) + '\n' for r in rows), encoding='utf-8')


def _run_repo_cli(prs, *, starts_log, labels_of, extra_args=()):
    """Run tune.main(['--repo', 'owner/repo', ...]) with stubbed gh pr list, temp start log, and stubbed labels."""
    def fake_run(cmd, **_kw):
        if cmd[:3] == ['gh', 'pr', 'list']:
            return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(prs), stderr='')
        raise AssertionError('unexpected subprocess command: %r' % (cmd,))

    out = io.StringIO()
    err = io.StringIO()
    stack = contextlib.ExitStack()
    with stack:
        stack.enter_context(patch.dict(os.environ, {'WORKER_DURATIONS_LOG': str(starts_log)}))
        stack.enter_context(patch.object(tune.subprocess, 'run', side_effect=fake_run))
        if hasattr(tune, '_fleet_watch'):
            stack.enter_context(patch.object(tune._fleet_watch(), 'issue_label_names_or_none', side_effect=labels_of))
        stack.enter_context(contextlib.redirect_stdout(out))
        stack.enter_context(contextlib.redirect_stderr(err))
        rc = tune.main(['--repo', 'owner/repo', *extra_args])
    return rc, out.getvalue(), err.getvalue()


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


class FixRoundRegressions(unittest.TestCase):
    def test_build_and_total_count_from_builder_dispatch(self):
        # 22 merged PRs closing size:M issues: dispatch 15m before PR open, checks green 3m after open,
        # Review 2m, Verify 5m, Merge 1m -> Build p75 = 18, Total p75 = 26, both budgets unchanged (15, 28).
        pairs = [
            _merged_pr(i, coding_m=15, build_after_pr_m=3, review_m=2, verify_m=5, merge_m=1)
            for i in range(1, 23)
        ]
        prs = [p for p, _ in pairs]
        starts = [s for _, s in pairs]
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / 'worker-durations.jsonl'
            _write_starts_log(log_file, starts)
            rc, stdout, stderr = _run_repo_cli(
                prs, starts_log=log_file, labels_of=lambda _r, _n: ['size:M'], extra_args=('--json',),
            )
            self.assertEqual(rc, 0, stderr)
            data = json.loads(stdout)
            m = data['report']['stage_budgets']['M']
            self.assertEqual(m['Build']['n'], 22)
            self.assertEqual(m['Build']['p75'], 18.0)
            self.assertEqual(m['Build']['proposed'], 15)
            self.assertEqual(m['Total']['n'], 22)
            self.assertEqual(m['Total']['p75'], 26.0)
            self.assertEqual(m['Total']['proposed'], 28)

            # Explicit --starts-log flag works identically.
            rc2, stdout2, stderr2 = _run_repo_cli(
                prs,
                starts_log=Path(tmp) / 'unused.jsonl',
                labels_of=lambda _r, _n: ['size:M'],
                extra_args=('--starts-log', str(log_file), '--json'),
            )
            self.assertEqual(rc2, 0, stderr2)
            m2 = json.loads(stdout2)['report']['stage_budgets']['M']
            self.assertEqual(m2['Build']['p75'], 18.0)
            self.assertEqual(m2['Total']['p75'], 26.0)

    def test_missing_or_late_start_gives_no_build_or_total_sample(self):
        pairs = [
            _merged_pr(i, coding_m=15, build_after_pr_m=3, review_m=2, verify_m=5, merge_m=1, start_offset_m=1.0)
            for i in range(1, 23)
        ]
        prs = [p for p, _ in pairs]
        late_starts = [s for _, s in pairs]
        with tempfile.TemporaryDirectory() as tmp:
            missing_log = Path(tmp) / 'missing.jsonl'
            rc, stdout, stderr = _run_repo_cli(
                prs, starts_log=missing_log, labels_of=lambda _r, _n: ['size:M'], extra_args=('--json',),
            )
            self.assertEqual(rc, 0, stderr)
            m = json.loads(stdout)['report']['stage_budgets']['M']
            self.assertEqual(m['Build']['n'], 0)
            self.assertEqual(m['Build']['reason'], 'insufficient_samples')
            self.assertEqual(m['Total']['n'], 0)
            self.assertEqual(m['Total']['reason'], 'insufficient_samples')
            self.assertEqual(m['Review']['n'], 22)

            late_log = Path(tmp) / 'late.jsonl'
            _write_starts_log(late_log, late_starts)
            rc2, stdout2, stderr2 = _run_repo_cli(
                prs, starts_log=late_log, labels_of=lambda _r, _n: ['size:M'], extra_args=('--json',),
            )
            self.assertEqual(rc2, 0, stderr2)
            m2 = json.loads(stdout2)['report']['stage_budgets']['M']
            self.assertEqual(m2['Build']['n'], 0)
            self.assertEqual(m2['Build']['reason'], 'insufficient_samples')
            self.assertEqual(m2['Total']['n'], 0)
            self.assertEqual(m2['Total']['reason'], 'insufficient_samples')
            self.assertEqual(m2['Review']['n'], 22)

    def test_size_comes_from_closing_issue(self):
        # 25 PRs each closing a size:S issue, no label on the PR -> S n=25, M n=0, each issue read once.
        pairs = [
            _merged_pr(i, coding_m=4, build_after_pr_m=2, review_m=1.5, verify_m=4, merge_m=1)
            for i in range(1, 26)
        ]
        prs = [p for p, _ in pairs]
        starts = [s for _, s in pairs]
        calls = []

        def fake_labels(repo, number):
            calls.append((repo, int(number)))
            return ['size:S']

        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / 'worker-durations.jsonl'
            _write_starts_log(log_file, starts)
            rc, stdout, stderr = _run_repo_cli(
                prs, starts_log=log_file, labels_of=fake_labels, extra_args=('--json',),
            )
            self.assertEqual(rc, 0, stderr)
            data = json.loads(stdout)
            self.assertEqual(data['report']['stage_budgets']['S']['Build']['n'], 25)
            self.assertEqual(data['report']['stage_budgets']['S']['Review']['n'], 25)
            self.assertEqual(data['report']['stage_budgets']['M']['Build']['n'], 0)
            self.assertEqual(data['report']['stage_budgets']['M']['Review']['n'], 0)
            self.assertEqual(len(calls), 25)

    def test_unreadable_issue_labels_skip_the_pr(self):
        pairs = [
            _merged_pr(i, coding_m=4, build_after_pr_m=2, review_m=1.5, verify_m=4, merge_m=1)
            for i in range(1, 26)
        ]
        prs = [p for p, _ in pairs]
        starts = [s for _, s in pairs]
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / 'worker-durations.jsonl'
            _write_starts_log(log_file, starts)
            rc, stdout, stderr = _run_repo_cli(
                prs, starts_log=log_file, labels_of=lambda _r, _n: None, extra_args=('--json',),
            )
            self.assertEqual(rc, 0, stderr)
            data = json.loads(stdout)
            self.assertEqual(data['meta']['prs_skipped'], 25)
            self.assertEqual(data['meta']['prs_used'], 0)
            for size in ('S', 'M', 'L'):
                for stage in tune.STAGE_NAMES:
                    self.assertEqual(data['report']['stage_budgets'][size][stage]['n'], 0)

    def test_rework_round_gives_no_build_or_review_sample(self):
        # Review FAIL on head A, then PASS receipts on head B -> only Verify, Merge, Total counted.
        pairs = [
            _merged_pr(
                i,
                coding_m=10,
                build_after_pr_m=3,
                review_m=2,
                verify_m=5,
                merge_m=1,
                rework_from_head=_head_sha(9000 + i),
            )
            for i in range(1, 23)
        ]
        prs = [p for p, _ in pairs]
        starts = [s for _, s in pairs]
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / 'worker-durations.jsonl'
            _write_starts_log(log_file, starts)
            rc, stdout, stderr = _run_repo_cli(
                prs, starts_log=log_file, labels_of=lambda _r, _n: ['size:M'], extra_args=('--json',),
            )
            self.assertEqual(rc, 0, stderr)
            m = json.loads(stdout)['report']['stage_budgets']['M']
            self.assertEqual(m['Build']['n'], 0)
            self.assertEqual(m['Review']['n'], 0)
            self.assertEqual(m['Verify']['n'], 22)
            self.assertEqual(m['Merge']['n'], 22)
            self.assertEqual(m['Total']['n'], 22)

    def test_no_verdict_gives_no_merge_sample(self):
        # Review PASS then merge with no Verdict PASS -> no Merge or Verify sample.
        pairs = [
            _merged_pr(i, coding_m=4, build_after_pr_m=2, review_m=1.5, merge_m=1.0, include_verdict=False)
            for i in range(1, 23)
        ]
        prs = [p for p, _ in pairs]
        starts = [s for _, s in pairs]
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / 'worker-durations.jsonl'
            _write_starts_log(log_file, starts)
            rc, stdout, stderr = _run_repo_cli(
                prs, starts_log=log_file, labels_of=lambda _r, _n: ['size:M'], extra_args=('--json',),
            )
            self.assertEqual(rc, 0, stderr)
            m = json.loads(stdout)['report']['stage_budgets']['M']
            self.assertEqual(m['Merge']['n'], 0)
            self.assertEqual(m['Verify']['n'], 0)
            self.assertEqual(m['Review']['n'], 22)

    def test_stall_idle_zero_stays_off(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg_path = root / 'fleet-watch.json'
            input_path = root / 'samples.json'
            cfg_path.write_text(json.dumps({'worker_stall': {'stall_idle_seconds': 0}}) + '\n', encoding='utf-8')
            input_path.write_text(json.dumps({'stall_idle_minutes': [9.0] * 25}), encoding='utf-8')
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = tune.main(['--input', str(input_path), '--apply', str(cfg_path), '--json'])
            self.assertEqual(rc, 0)
            data = json.loads(out.getvalue())
            self.assertEqual(data['changes'], [])
            self.assertFalse(data['applied'])
            saved = json.loads(cfg_path.read_text(encoding='utf-8'))
            self.assertEqual(saved['worker_stall']['stall_idle_seconds'], 0)

    def test_gh_timeout_is_a_short_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / 'fleet-watch.json'
            original = '{"worker_stall": {"stall_idle_seconds": 900}}\n'
            cfg_path.write_text(original, encoding='utf-8')
            err = io.StringIO()
            with patch.object(tune.subprocess, 'run', side_effect=subprocess.TimeoutExpired(['gh', 'pr', 'list'], 60)), \
                    contextlib.redirect_stderr(err):
                rc = tune.main(['--repo', 'owner/repo', '--apply', str(cfg_path)])
            self.assertEqual(rc, 1)
            lines = [ln for ln in err.getvalue().splitlines() if ln.strip()]
            self.assertEqual(len(lines), 1)
            self.assertTrue(lines[0].startswith('tune-worker-budgets:'))
            self.assertEqual(cfg_path.read_text(encoding='utf-8'), original)

    def test_apply_keeps_symlink(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            real_cfg = root / 'real-fleet-watch.json'
            cfg_link = root / 'fleet-watch.json'
            input_path = root / 'samples.json'
            real_cfg.write_text(json.dumps({'stage_budgets': {'L': {'Build': 25}}}) + '\n', encoding='utf-8')
            cfg_link.symlink_to(real_cfg)
            input_path.write_text(json.dumps({'stage_budgets': {'L': {'Build': [12.0] * 25}}}), encoding='utf-8')
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = tune.main(['--input', str(input_path), '--apply', str(cfg_link), '--json'])
            self.assertEqual(rc, 0)
            self.assertTrue(json.loads(out.getvalue())['applied'])
            self.assertTrue(cfg_link.is_symlink())
            self.assertEqual(cfg_link.resolve(), real_cfg.resolve())
            saved = json.loads(real_cfg.read_text(encoding='utf-8'))
            self.assertEqual(saved['stage_budgets']['L']['Build'], 14)


class PrExtractionAndCli(unittest.TestCase):
    def test_pr_list_skips_parked_drafts_over_240_minutes(self):
        pairs = [_merged_pr(i, coding_m=6, build_after_pr_m=3, review_m=2, verify_m=5, merge_m=1)
                 for i in range(1, 23)]
        pairs += [_merged_pr(100 + i, coding_m=200, build_after_pr_m=50, review_m=5, verify_m=5, merge_m=1)
                  for i in range(5)]
        pairs += [_merged_pr(200 + i, coding_m=1, build_after_pr_m=1, review_m=1, verify_m=1, merge_m=1, draft=True)
                  for i in range(3)]
        prs = [p for p, _ in pairs]
        starts = [s for _, s in pairs]
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / 'worker-durations.jsonl'
            _write_starts_log(log_file, starts)
            rc, stdout, stderr = _run_repo_cli(
                prs, starts_log=log_file, labels_of=lambda _r, _n: ['size:M'], extra_args=('--json',),
            )
            self.assertEqual(rc, 0, stderr)
            data = json.loads(stdout)
            self.assertEqual(data['meta']['prs_used'], 22)
            self.assertEqual(data['meta']['prs_skipped'], 8)
            m = data['report']['stage_budgets']['M']
            self.assertEqual(m['Build']['proposed'], 11)
            self.assertEqual(m['Review']['proposed'], 3)
            self.assertEqual(m['Verify']['proposed'], 6)
            self.assertEqual(m['Merge']['proposed'], 2)
            self.assertEqual(m['Total']['proposed'], 20)

    def test_raw_input_without_repo_skips_unsized_prs_but_honors_explicit_size(self):
        pr_unsized, s1 = _merged_pr(1, coding_m=6, build_after_pr_m=3)
        pr_explicit, s2 = _merged_pr(2, coding_m=6, build_after_pr_m=3)
        pr_explicit['size'] = 'S'
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / 'worker-durations.jsonl'
            input_path = Path(tmp) / 'prs.json'
            _write_starts_log(log_file, [s1, s2])
            input_path.write_text(json.dumps([pr_unsized, pr_explicit]), encoding='utf-8')
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = tune.main(['--input', str(input_path), '--starts-log', str(log_file), '--json'])
            self.assertEqual(rc, 0)
            data = json.loads(out.getvalue())
            self.assertEqual(data['meta']['prs_used'], 1)
            self.assertEqual(data['meta']['prs_skipped'], 1)
            self.assertEqual(data['report']['stage_budgets']['S']['Build']['n'], 1)
            self.assertEqual(data['report']['stage_budgets']['M']['Build']['n'], 0)

    def test_text_summary_mentions_builder_dispatch_and_missing_starts(self):
        pairs = [_merged_pr(i, coding_m=6, build_after_pr_m=3) for i in range(1, 5)]
        prs = [p for p, _ in pairs]
        with tempfile.TemporaryDirectory() as tmp:
            rc, stdout, stderr = _run_repo_cli(
                prs, starts_log=Path(tmp) / 'none.jsonl', labels_of=lambda _r, _n: ['size:M'],
            )
            self.assertEqual(rc, 0, stderr)
            self.assertIn('builder dispatch', stdout.lower())
            self.assertIn('4', stdout)

    def test_apply_skips_noop_writes_and_preserves_other_keys(self):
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
            input_path.write_text(json.dumps({'stall_idle_minutes': [10] * 10}), encoding='utf-8')
            before_mtime = cfg_path.stat().st_mtime_ns
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = tune.main(['--input', str(input_path), '--apply', str(cfg_path), '--json'])
            self.assertEqual(rc, 0)
            self.assertFalse(json.loads(out.getvalue())['applied'])
            self.assertEqual(cfg_path.stat().st_mtime_ns, before_mtime)


if __name__ == '__main__':
    unittest.main()
