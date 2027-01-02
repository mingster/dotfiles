"""Unit tests for script/issue-regroup.py (#3677).

Run: python3 -m unittest script/tests/test_issue_regroup.py
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'script' / 'issue-regroup.py'
SKILL_MD = ROOT / 'templates' / 'agent-team' / '.agents' / 'skills' / 'issue-regroup' / 'SKILL.md'
ARCHITECT_PM = ROOT / 'templates' / 'agent-team' / '.claude' / 'agents' / 'architect-pm.md'
ARCHITECT_PM_WORK = ROOT / 'templates' / 'agent-team' / 'docs' / 'agents' / 'architect-pm-work.md'


def _make_body(
    allowed: list[str],
    *,
    tests: str = 'web/src/__tests__/dummy.test.ts',
    extra_lines: list[str] | None = None,
    include_headers: bool = True,
) -> str:
    lines: list[str] = []
    if include_headers:
        lines.extend([
            'Cause: user-bug',
            'Evidence: repro at web/src/components/CartDrawer.tsx:12',
            'Grill approved: Owner 2027-01-02',
            'UX reviewed: exempt (test fixture)',
            'Sales reviewed: exempt (test fixture)',
            'Mobile parity: web-only (test fixture)',
            'Simulator: no',
        ])
        if tests is not None:
            lines.append(f'Tests: {tests}')
    if extra_lines:
        lines.extend(extra_lines)
    lines.extend(['', '## Allowed files'])
    for item in allowed:
        lines.append(f'- {item}')
    if include_headers:
        lines.extend([
            '',
            '## Out of scope',
            '- Unrelated modules',
            '',
            '## Acceptance',
            '- [ ] Behavior passes',
            '',
            '## Verify',
            'bash script/checks-local.sh',
        ])
    return '\n'.join(lines) + '\n'


class IssueRegroupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='issue-regroup-test-'))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.repo = self.tmp / 'repo'
        self.repo.mkdir()
        subprocess.run(['git', 'init', '-q', '-b', 'main', str(self.repo)], check=True)
        subprocess.run(['git', '-C', str(self.repo), 'config', 'user.email', 'dev@example.com'], check=True)
        subprocess.run(['git', '-C', str(self.repo), 'config', 'user.name', 'Dev'], check=True)
        self._write_repo_file('README.md', '# fixture\n')
        subprocess.run(['git', '-C', str(self.repo), 'add', 'README.md'], check=True)
        subprocess.run(['git', '-C', str(self.repo), 'commit', '-qm', 'init'], check=True)

    def _write_repo_file(self, rel: str, content: str) -> Path:
        full = self.repo / rel
        full.parent.mkdir(parents=True, exist_ok=True)
        full.write_text(content, encoding='utf-8')
        return full

    def _commit_all(self, msg: str = 'add files') -> None:
        subprocess.run(['git', '-C', str(self.repo), 'add', '-A'], check=True)
        subprocess.run(['git', '-C', str(self.repo), 'commit', '-qm', msg], check=True)

    def _write_issues(self, issues: object, name: str = 'issues.json') -> Path:
        path = self.tmp / name
        path.write_text(json.dumps(issues), encoding='utf-8')
        return path

    def _run_cli(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_help_exits_zero(self):
        proc = self._run_cli('--help')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn('--repo-root', proc.stdout)
        self.assertIn('--json', proc.stdout)

    def test_merge_positive_and_hot_file_graph(self):
        issues = [
            {
                'number': 101,
                'title': 'Fix CartDrawer empty state',
                'labels': [{'name': 'ready-for-agent'}, {'name': 'P2'}],
                'body': _make_body([
                    'web/src/components/CartDrawer.tsx',
                    'web/src/lib/cart-empty.ts',
                ]),
            },
            {
                'number': 102,
                'title': 'Fix CartDrawer quantity badge',
                'labels': [{'name': 'needs-triage'}, {'name': 'P1'}],
                'body': _make_body([
                    'web/src/components/CartDrawer.tsx',
                    'web/src/lib/cart-qty.ts',
                    'changelog.d/102-cart.md',
                ]),
            },
            {
                'number': 103,
                'title': 'Already in progress issue (skipped)',
                'labels': [{'name': 'status:進行中'}, {'name': 'ready-for-agent'}],
                'body': _make_body(['web/src/components/CartDrawer.tsx']),
            },
            {
                'number': 104,
                'title': 'Tracking epic (skipped)',
                'labels': [{'name': 'tracking'}, {'name': 'needs-triage'}],
                'body': _make_body(['web/src/components/CartDrawer.tsx']),
            },
        ]
        issues_file = self._write_issues(issues)
        proc = self._run_cli('--input', str(issues_file), '--repo-root', str(self.repo), '--json')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)

        self.assertEqual(data['analyzed_count'], 2)
        self.assertEqual(data['skipped_count'], 2)
        self.assertEqual(len(data['hot_files']), 1)
        self.assertEqual(data['hot_files'][0]['file'], 'web/src/components/CartDrawer.tsx')
        self.assertEqual(data['hot_files'][0]['issues'], [101, 102])

        merges = data['actions']['MERGE']
        self.assertEqual(len(merges), 1)
        self.assertEqual(merges[0]['keep'], 102)  # P1 wins over P2
        self.assertEqual(merges[0]['absorb'], [101])
        self.assertEqual(merges[0]['risk_lane'], 'standard')
        self.assertEqual(merges[0]['platform'], 'web')
        self.assertEqual(merges[0]['combined_non_test_count'], 3)
        self.assertEqual(merges[0]['shared_files'], ['web/src/components/CartDrawer.tsx'])

        # Scorecard verifies hot-file collision reduction (1 -> 0)
        sc = data['scorecard']
        self.assertEqual(sc['verdict'], 'VERIFIED')
        self.assertEqual(sc['metrics']['hot_file_collision_pairs']['baseline'], 1)
        self.assertEqual(sc['metrics']['hot_file_collision_pairs']['treatment'], 0)
        self.assertEqual(sc['metrics']['hot_file_collision_pairs']['delta'], -1)

        # Deterministic output across repeated runs
        proc2 = self._run_cli('--input', str(issues_file), '--repo-root', str(self.repo), '--json')
        self.assertEqual(proc.stdout, proc2.stdout)

    def test_merge_negative_never_crosses_risk_lanes_platforms_size_or_p0(self):
        issues = [
            # 201 (money-path via Secops: required) vs 202 (standard) sharing web/src/lib/checkout.ts
            {
                'number': 201,
                'title': 'Secops checkout change',
                'labels': ['ready-for-agent', 'P1'],
                'body': _make_body(
                    ['web/src/lib/checkout.ts'],
                    extra_lines=['Secops: required'],
                ),
            },
            {
                'number': 202,
                'title': 'Standard checkout helper change',
                'labels': ['ready-for-agent', 'P1'],
                'body': _make_body(['web/src/lib/checkout.ts']),
            },
            # 203 (owner-gated via root .claude/hooks/*) vs 204 (standard)
            {
                'number': 203,
                'title': 'Root hook change',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(['.claude/hooks/guard-bash.py']),
            },
            {
                'number': 204,
                'title': 'Regular script change',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(['script/check-appdir.sh']),
            },
            # 213 (owner-gated + standard mixed on root .claude/hooks/*) -> must SPLIT, never MERGE with 203
            {
                'number': 213,
                'title': 'Mixed root hook and script change',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(['.claude/hooks/guard-bash.py', 'script/check-appdir.sh']),
            },
            # 205 (web) vs 206 (ios)
            {
                'number': 205,
                'title': 'Web login screen',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(['web/src/components/LoginForm.tsx']),
            },
            {
                'number': 206,
                'title': 'iOS login screen',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(['ios/App/LoginView.swift']),
            },
            # 207 & 208 share a core file, same lane/platform, but combined non-test = 7 > 6
            {
                'number': 207,
                'title': 'Large overlap A',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body([
                    'web/src/components/SharedTable.tsx',
                    'web/src/lib/a1.ts',
                    'web/src/lib/a2.ts',
                    'web/src/lib/a3.ts',
                ]),
            },
            {
                'number': 208,
                'title': 'Large overlap B',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body([
                    'web/src/components/SharedTable.tsx',
                    'web/src/lib/b1.ts',
                    'web/src/lib/b2.ts',
                    'web/src/lib/b3.ts',
                ]),
            },
            # 209 (P0) vs 210 (P1) sharing a file -> P0 never merges
            {
                'number': 209,
                'title': 'Urgent P0 fix',
                'labels': ['ready-for-agent', 'P0'],
                'body': _make_body(['web/src/lib/urgent.ts']),
            },
            {
                'number': 210,
                'title': 'Non-urgent P1 fix',
                'labels': ['ready-for-agent', 'P1'],
                'body': _make_body(['web/src/lib/urgent.ts']),
            },
            # 211 & 212 share only locale translation.json -> no core component overlap
            {
                'number': 211,
                'title': 'Copy A',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(['web/src/app/i18n/locales/tw/translation.json']),
            },
            {
                'number': 212,
                'title': 'Copy B',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(['web/src/app/i18n/locales/tw/translation.json']),
            },
        ]
        issues_file = self._write_issues(issues)
        proc = self._run_cli('--input', str(issues_file), '--repo-root', str(self.repo), '--json')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        self.assertEqual(data['actions']['MERGE'], [], f'unexpected merges: {data["actions"]["MERGE"]}')
        by_num = {row['number']: row for row in data['issues']}
        self.assertEqual(by_num[203]['risk_lanes'], ['owner-gated'])
        splits = {s['issue']: s for s in data['actions']['SPLIT']}
        self.assertIn(213, splits)
        self.assertTrue(any('owner-gated' in r for r in splits[213]['reasons']))

    def test_split_candidates_mixed_risk_cross_platform_and_oversized(self):
        issues = [
            # Mixed risk: money-path + pure UI copy
            {
                'number': 301,
                'title': 'Stripe refund logic and marketing copy',
                'labels': ['needs-triage', 'P1'],
                'body': _make_body([
                    'web/src/actions/payments/refund.ts',
                    'web/src/app/i18n/locales/tw/translation.json',
                ]),
            },
            # Mixed risk: owner-gated + standard code
            {
                'number': 302,
                'title': 'Guard hook plus helper script',
                'labels': ['needs-triage', 'P2'],
                'body': _make_body([
                    'script/lib/protected-paths.sh',
                    'script/check-appdir.sh',
                ]),
            },
            # Mixed platforms: web + ios + android
            {
                'number': 303,
                'title': 'Cross platform booking status',
                'labels': ['ready-for-agent', 'P1'],
                'body': _make_body([
                    'web/src/components/BookingCard.tsx',
                    'ios/App/BookingCardView.swift',
                    'android/app/src/BookingCard.kt',
                ]),
            },
            # Oversized: 9 non-test files (> 8)
            {
                'number': 304,
                'title': 'Nine-file sweeping edit',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body([f'web/src/lib/mod{i}.ts' for i in range(1, 10)]),
            },
            # Boundary: exactly 8 non-test files + 2 test files + changelog -> NOT oversized
            {
                'number': 305,
                'title': 'Eight-file boundary issue',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(
                    [f'web/src/lib/ok{i}.ts' for i in range(1, 9)]
                    + ['web/src/lib/__tests__/ok1.test.ts', 'changelog.d/305-ok.md']
                ),
            },
        ]
        issues_file = self._write_issues(issues)
        proc = self._run_cli('--input', str(issues_file), '--repo-root', str(self.repo), '--json')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)

        splits = {s['issue']: s for s in data['actions']['SPLIT']}
        self.assertEqual(sorted(splits.keys()), [301, 302, 303, 304])
        self.assertTrue(any('money-path' in r and 'ui-copy' in r for r in splits[301]['reasons']))
        self.assertTrue(any('owner-gated' in r for r in splits[302]['reasons']))
        self.assertTrue(any('mixed platforms' in r for r in splits[303]['reasons']))
        self.assertTrue(any('oversized: 9' in r for r in splits[304]['reasons']))
        self.assertNotIn(305, splits)
        self.assertEqual(data['scorecard']['metrics']['split_candidates']['baseline'], 4)
        self.assertEqual(data['scorecard']['metrics']['split_candidates']['treatment'], 0)

    def test_prefill_vague_placeholders_blast_radius_tests_and_missing_headers(self):
        # Create real source and test files in fixture git repo
        self._write_repo_file('web/src/components/CartDrawer.tsx', 'export function CartDrawer() { return null; }\n')
        self._write_repo_file(
            'web/src/components/__tests__/CartDrawer.test.tsx',
            'import { CartDrawer } from "../CartDrawer";\n',
        )
        self._write_repo_file(
            'web/src/components/__tests__/checkout-flow.test.tsx',
            'import { CartDrawer } from "../CartDrawer";\n',
        )
        self._write_repo_file(
            'web/src/ux-invariants/cart-contract.test.ts',
            'import { CartDrawer } from "@/components/CartDrawer";\n',
        )
        self._write_repo_file('web/src/lib/already-covered.ts', 'export const ok = 1;\n')
        self._write_repo_file(
            'web/src/lib/__tests__/already-covered.test.ts',
            'import { ok } from "../already-covered";\n',
        )
        self._commit_all('seed component and tests')

        issues = [
            {
                'number': 401,
                'title': 'CartDrawer polish with vague test lines',
                'labels': ['needs-triage', 'P1'],
                'body': _make_body(
                    [
                        'web/src/components/CartDrawer.tsx',
                        'ux-invariants/',
                        '`Matching unit tests`',
                    ],
                    tests='Matching unit tests',
                    include_headers=False,
                ),
            },
            {
                'number': 402,
                'title': 'Clean issue with concrete test already listed',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(
                    [
                        'web/src/lib/already-covered.ts',
                        'web/src/lib/__tests__/already-covered.test.ts',
                    ],
                    tests='web/src/lib/__tests__/already-covered.test.ts',
                ),
            },
        ]
        issues_file = self._write_issues(issues)
        proc = self._run_cli('--input', str(issues_file), '--repo-root', str(self.repo), '--json')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)

        prefills = {p['issue']: p for p in data['actions']['PREFILL']}
        self.assertIn(401, prefills)
        self.assertNotIn(402, prefills)

        p401 = prefills[401]
        self.assertTrue(any('Matching unit tests' in v for v in p401['vague_placeholders']))
        self.assertTrue(any('ux-invariants/' in v for v in p401['vague_placeholders']))
        discovered = {item['test_file']: item['method'] for item in p401['missing_tests']}
        self.assertEqual(discovered.get('web/src/components/__tests__/CartDrawer.test.tsx'), 'co-located')
        self.assertEqual(discovered.get('web/src/components/__tests__/checkout-flow.test.tsx'), 'git-grep')
        self.assertEqual(discovered.get('web/src/ux-invariants/cart-contract.test.ts'), 'git-grep')
        self.assertIn('Cause:', p401['missing_headers'])
        self.assertIn('UX reviewed:', p401['missing_headers'])
        self.assertIn('Mobile parity:', p401['missing_headers'])

        # Compact table mode works cleanly too
        proc_tbl = self._run_cli('--input', str(issues_file), '--repo-root', str(self.repo))
        self.assertEqual(proc_tbl.returncode, 0, proc_tbl.stderr)
        self.assertIn('PREFILL (1):', proc_tbl.stdout)
        self.assertIn('Scorecard (projected): VERIFIED', proc_tbl.stdout)

    def test_measured_baseline_scorecard_verified_and_not_verified(self):
        before = self._write_issues([
            {
                'number': 501,
                'title': 'Collision A',
                'labels': ['ready-for-agent', 'P1'],
                'body': _make_body(['web/src/components/Item.tsx', 'web/src/lib/x.ts']),
            },
            {
                'number': 502,
                'title': 'Collision B',
                'labels': ['ready-for-agent', 'P2'],
                'body': _make_body(['web/src/components/Item.tsx', 'web/src/lib/y.ts']),
            },
        ], name='before.json')
        after_good = self._write_issues([
            {
                'number': 501,
                'title': 'Merged A + B',
                'labels': ['ready-for-agent', 'P1'],
                'body': _make_body([
                    'web/src/components/Item.tsx',
                    'web/src/lib/x.ts',
                    'web/src/lib/y.ts',
                ]),
            },
        ], name='after-good.json')

        # Improved treatment -> VERIFIED
        proc_ok = self._run_cli(
            '--baseline', str(before),
            '--input', str(after_good),
            '--repo-root', str(self.repo),
            '--json',
        )
        self.assertEqual(proc_ok.returncode, 0, proc_ok.stderr)
        sc_ok = json.loads(proc_ok.stdout)['scorecard']
        self.assertEqual(sc_ok['mode'], 'measured')
        self.assertEqual(sc_ok['verdict'], 'VERIFIED')
        self.assertEqual(sc_ok['metrics']['hot_file_collision_pairs']['delta'], -1)

        # Unchanged treatment with defects -> NOT VERIFIED
        proc_same = self._run_cli(
            '--baseline', str(before),
            '--input', str(before),
            '--repo-root', str(self.repo),
            '--json',
        )
        self.assertEqual(proc_same.returncode, 0, proc_same.stderr)
        sc_same = json.loads(proc_same.stdout)['scorecard']
        self.assertEqual(sc_same['mode'], 'measured')
        self.assertEqual(sc_same['verdict'], 'NOT VERIFIED')

    def test_fail_closed_on_malformed_json_and_missing_repo_root(self):
        bad_json = self.tmp / 'broken.json'
        bad_json.write_text('{not valid json', encoding='utf-8')
        proc_bad = self._run_cli('--input', str(bad_json), '--repo-root', str(self.repo), '--json')
        self.assertNotEqual(proc_bad.returncode, 0)
        self.assertIn('JSON', proc_bad.stderr)

        non_list = self.tmp / 'dict.json'
        non_list.write_text('{"issues": []}', encoding='utf-8')
        proc_dict = self._run_cli('--input', str(non_list), '--repo-root', str(self.repo))
        self.assertNotEqual(proc_dict.returncode, 0)

        bool_num = self.tmp / 'bool-num.json'
        bool_num.write_text('[{"number": true, "title": "bad", "labels": ["needs-triage"]}]', encoding='utf-8')
        proc_bool = self._run_cli('--input', str(bool_num), '--repo-root', str(self.repo))
        self.assertNotEqual(proc_bool.returncode, 0)

        good = self._write_issues([])
        proc_no_root = self._run_cli('--input', str(good), '--repo-root', str(self.tmp / 'does-not-exist'))
        self.assertNotEqual(proc_no_root.returncode, 0)
        self.assertIn('--repo-root', proc_no_root.stderr)

        proc_missing_arg = self._run_cli('--input', str(good))
        self.assertNotEqual(proc_missing_arg.returncode, 0)

    def test_skill_and_architect_pm_wiring(self):
        self.assertTrue(SKILL_MD.is_file(), f'missing {SKILL_MD}')
        skill_text = SKILL_MD.read_text(encoding='utf-8')
        self.assertRegex(skill_text, r'^---\nname: issue-regroup\ndescription: .+\n---')
        for token in ('script/issue-regroup.py', 'brief-lint.sh', 'VERIFIED', 'NOT VERIFIED'):
            self.assertIn(token, skill_text)
        # No spaced dashes between words outside code blocks/inline code
        in_fence = False
        dash_re = re.compile(r'(?<=\w) (?:—|–|-) (?=\w)')
        for lineno, raw in enumerate(skill_text.splitlines(), 1):
            if raw.lstrip().startswith('```'):
                in_fence = not in_fence
                continue
            if in_fence:
                continue
            cleaned = re.sub(r'`[^`]*`', '', raw)
            self.assertIsNone(dash_re.search(cleaned), f'spaced dash at SKILL.md:{lineno}: {raw}')

        pm_text = ARCHITECT_PM.read_text(encoding='utf-8')
        pm_work_text = ARCHITECT_PM_WORK.read_text(encoding='utf-8')
        self.assertIn('issue-regroup', pm_text)
        self.assertIn('script/issue-regroup.py', pm_work_text)
        self.assertIn('issue-regroup/SKILL.md', pm_work_text)


if __name__ == '__main__':
    unittest.main()
