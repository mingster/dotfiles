"""Tests for changelog.d/ directory exemption in script/check-issue-overlap.sh (#2982)."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()  # before any test sets HOME

SCRIPT = Path(__file__).parent.parent / 'check-issue-overlap.sh'


def run_overlap(issue_body, inflight=None, prs=None, issue_num=100):
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        fake = tmp_path / 'fake'
        bin_dir = tmp_path / 'bin'
        home = tmp_path / 'home'
        fake.mkdir()
        bin_dir.mkdir()
        home.mkdir()

        (fake / f'issue-{issue_num}.md').write_text(issue_body, encoding='utf-8')
        (fake / 'inflight.json').write_text(json.dumps(inflight or []), encoding='utf-8')
        (fake / 'prs.json').write_text(json.dumps(prs or []), encoding='utf-8')

        gh = bin_dir / 'gh'
        gh.write_text(
            '#!/usr/bin/env bash\n'
            'case "$1 $2" in\n'
            '  "issue view") cat "$FAKE/issue-$3.md" ;;\n'
            '  "issue list") cat "$FAKE/inflight.json" ;;\n'
            '  "pr list") cat "$FAKE/prs.json" ;;\n'
            '  *) exit 1 ;;\n'
            'esac\n',
            encoding='utf-8',
        )
        gh.chmod(0o755)

        env = dict(
            os.environ,
            HOME=str(home),
            FAKE=str(fake),
            FLEET_WATCH_CONFIG=str(tmp_path / 'missing-config.json'),
            PATH=f'{bin_dir}{os.pathsep}{os.environ["PATH"]}',
        )
        return subprocess.run(
            ['bash', str(SCRIPT), str(issue_num)],
            cwd=tmp,
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )


def allowed_body(*paths):
    lines = '\n'.join(f'- {p}' for p in paths)
    return f'Work item.\n\n## Allowed files\n{lines}\n'


class ChangelogDirOverlapTests(unittest.TestCase):
    def test_dir_in_inflight_vs_fragment_in_issue_has_no_overlap(self):
        r = run_overlap(
            allowed_body('script/alpha.sh', 'changelog.d/999-a.md'),
            inflight=[{'number': 101, 'body': allowed_body('script/beta.sh', 'changelog.d/')}],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertNotIn('overlap:', r.stderr)

    def test_dir_in_issue_vs_fragment_in_inflight_has_no_overlap(self):
        r = run_overlap(
            allowed_body('script/alpha.sh', 'changelog.d/'),
            inflight=[{'number': 101, 'body': allowed_body('script/beta.sh', 'changelog.d/999-a.md')}],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertNotIn('overlap:', r.stderr)

    def test_dir_vs_dir_in_inflight_has_no_overlap(self):
        r = run_overlap(
            allowed_body('script/alpha.sh', 'changelog.d/'),
            inflight=[{'number': 101, 'body': allowed_body('script/beta.sh', 'changelog.d/')}],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertNotIn('overlap:', r.stderr)

    def test_distinct_fragments_in_inflight_have_no_overlap(self):
        r = run_overlap(
            allowed_body('script/alpha.sh', 'changelog.d/999-a.md'),
            inflight=[{'number': 101, 'body': allowed_body('script/beta.sh', 'changelog.d/998-b.md')}],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)

    def test_dir_in_issue_vs_fragment_in_open_pr_has_no_overlap(self):
        r = run_overlap(
            allowed_body('script/alpha.sh', 'changelog.d/'),
            prs=[{'number': 201, 'body': 'Closes #101', 'files': [{'path': 'changelog.d/998-b.md'}]}],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertNotIn('overlap:', r.stderr)

    def test_distinct_fragment_vs_open_pr_fragment_has_no_overlap(self):
        r = run_overlap(
            allowed_body('script/alpha.sh', 'changelog.d/999-a.md'),
            prs=[{'number': 201, 'body': 'Closes #101', 'files': [{'path': 'changelog.d/998-b.md'}]}],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)

    def test_nested_changelog_dir_vs_fragment_has_no_overlap(self):
        r = run_overlap(
            allowed_body('packages/api/changelog.d/'),
            prs=[{'number': 202, 'body': 'Closes #102', 'files': [{'path': 'packages/api/changelog.d/998-b.md'}]}],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)

    def test_same_fragment_filename_in_inflight_still_overlaps(self):
        r = run_overlap(
            allowed_body('script/alpha.sh', 'changelog.d/999-same.md'),
            inflight=[{'number': 101, 'body': allowed_body('script/beta.sh', 'changelog.d/999-same.md')}],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: changelog.d/999-same.md', r.stderr)

    def test_same_fragment_filename_in_open_pr_still_overlaps(self):
        r = run_overlap(
            allowed_body('script/alpha.sh', 'changelog.d/999-same.md'),
            prs=[{'number': 201, 'body': 'Closes #101', 'files': [{'path': 'changelog.d/999-same.md'}]}],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: changelog.d/999-same.md', r.stderr)

    def test_dir_plus_exact_collision_still_overlaps(self):
        r = run_overlap(
            allowed_body('changelog.d/', 'changelog.d/999-same.md'),
            prs=[{'number': 201, 'body': 'Closes #101', 'files': [{'path': 'changelog.d/999-same.md'}]}],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: changelog.d/999-same.md', r.stderr)

    def test_non_changelog_dir_overlap_in_inflight_still_blocks(self):
        r = run_overlap(
            allowed_body('src/foo/'),
            inflight=[{'number': 101, 'body': allowed_body('src/foo/bar.ts')}],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: src/foo/', r.stderr)

    def test_non_changelog_dir_overlap_in_open_pr_still_blocks(self):
        r = run_overlap(
            allowed_body('src/foo/'),
            prs=[{'number': 201, 'body': 'Closes #101', 'files': [{'path': 'src/foo/bar.ts'}]}],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: src/foo/bar.ts', r.stderr)

    def test_changelog_dir_exemption_does_not_mask_code_overlap(self):
        r = run_overlap(
            allowed_body('changelog.d/', 'src/foo.py'),
            prs=[
                {
                    'number': 201,
                    'body': 'Closes #101',
                    'files': [{'path': 'changelog.d/998-b.md'}, {'path': 'src/foo.py'}],
                }
            ],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: src/foo.py', r.stderr)

    def test_similar_suffix_dir_is_not_exempt(self):
        r = run_overlap(
            allowed_body('my-changelog.d/'),
            prs=[{'number': 201, 'body': 'Closes #101', 'files': [{'path': 'my-changelog.d/998-b.md'}]}],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: my-changelog.d/998-b.md', r.stderr)


class RouteGroupParenOverlapTests(unittest.TestCase):
    def test_different_route_group_files_under_same_prefix_pass(self):
        r = run_overlap(
            allowed_body('web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/rsvp/x.ts'),
            inflight=[
                {
                    'number': 101,
                    'body': allowed_body(
                        'web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/front-desk/y.ts'
                    ),
                }
            ],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertNotIn('overlap:', r.stderr)

    def test_different_top_level_route_groups_pass(self):
        r = run_overlap(
            allowed_body('web/src/app/(root)/a.tsx'),
            inflight=[{'number': 101, 'body': allowed_body('web/src/app/storeAdmin/(dashboard)/b.tsx')}],
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertNotIn('overlap:', r.stderr)

    def test_same_route_group_file_collides(self):
        path = 'web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/rsvp/x.ts'
        r = run_overlap(
            allowed_body(path),
            inflight=[{'number': 101, 'body': allowed_body(path)}],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn(f'overlap: {path}', r.stderr)

    def test_route_group_folder_above_file_collides(self):
        r = run_overlap(
            allowed_body('web/src/app/(root)/checkout/a.tsx'),
            inflight=[{'number': 101, 'body': allowed_body('web/src/app/(root)/')}],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: web/src/app/(root)/checkout/a.tsx', r.stderr)

    def test_route_group_folder_above_open_pr_file_collides(self):
        r = run_overlap(
            allowed_body('web/src/app/(root)/'),
            prs=[
                {
                    'number': 201,
                    'body': 'Closes #101',
                    'files': [{'path': 'web/src/app/(root)/checkout/a.tsx'}],
                }
            ],
        )
        self.assertEqual(r.returncode, 1)
        self.assertIn('overlap: web/src/app/(root)/checkout/a.tsx', r.stderr)


class CrossCallerOverlapParityTests(unittest.TestCase):
    """#3340: fleet-watch.py, check-issue-overlap.sh, and issue-label-gate.sh agree on glob, brace, and folder cases."""

    CASES = (
        ('glob_match', 'web/src/app/i18n/locales/*/mobile.json', 'web/src/app/i18n/locales/en/mobile.json', True),
        ('glob_disjoint_filename', 'web/src/app/i18n/locales/*/mobile.json', 'web/src/app/i18n/locales/en/customer.json', False),
        ('glob_vs_glob_disjoint', 'web/src/app/i18n/locales/*/mobile.json', 'web/src/app/i18n/locales/*/customer.json', False),
        ('brace_match', 'web/src/app/i18n/locales/{en,jp}/customer.json', 'web/src/app/i18n/locales/jp/customer.json', True),
        ('brace_disjoint', 'web/src/app/i18n/locales/{id,vi,th}/customer.json', 'web/src/app/i18n/locales/en/customer.json', False),
        ('folder_above_file', 'src/payments/', 'src/payments/charge.ts', True),
        ('folder_disjoint', 'src/payments/', 'src/orders/charge.ts', False),
        ('segment_wildcard_match', 'android/app/src/main/res/values*/strings*.xml', 'android/app/src/main/res/values-ja/strings_rsvp.xml', True),
        ('segment_wildcard_disjoint', 'android/app/src/main/res/values*/strings_rsvp.xml', 'android/app/src/main/res/values-ja/strings_orders.xml', False),
    )

    @classmethod
    def setUpClass(cls):
        import importlib.util
        fw_path = Path(__file__).parent.parent / 'fleet-watch.py'
        spec = importlib.util.spec_from_file_location('_parity_fw', fw_path)
        cls.fw = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.fw)
        cls.gate_script = Path(__file__).parent.parent / 'issue-label-gate.sh'
        cls.overlap_py = Path(__file__).parent.parent / 'lib' / 'overlap_paths.py'

    def _run_label_gate_overlap(self, path_a, path_b):
        body_a = (
            'Work item.\n'
            'Cause: user-bug\n'
            'Evidence: overlap fixture repro\n\n'
            '## Acceptance\n- [ ] ok\n\n'
            '## Out of scope\n- none\n\n'
            '## Verify\n- echo ok\n\n'
            f'## Allowed files\n- {path_a}\n'
        )
        body_b = allowed_body(path_b)
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake = tmp_path / 'fake'
            bin_dir = tmp_path / 'bin'
            home = tmp_path / 'home'
            fake.mkdir()
            bin_dir.mkdir()
            home.mkdir()
            (fake / 'view.json').write_text(
                json.dumps({'body': body_a, 'labels': [{'name': 'needs-triage'}, {'name': 'P2'}]}),
                encoding='utf-8',
            )
            (fake / 'ready.json').write_text(
                json.dumps([{'number': 101, 'body': body_b, 'labels': [{'name': 'ready-for-agent'}]}]),
                encoding='utf-8',
            )
            gh = bin_dir / 'gh'
            gh.write_text(
                '#!/usr/bin/env bash\n'
                'case "$1 $2" in\n'
                '  "issue view")\n'
                '    if [[ " $* " == *" -q .body "* ]]; then jq -r .body "$FAKE/view.json"; else cat "$FAKE/view.json"; fi ;;\n'
                '  "issue list")\n'
                '    if [[ " $* " == *" ready-for-agent "* ]]; then cat "$FAKE/ready.json"; else echo "[]"; fi ;;\n'
                '  "pr list") echo "[]" ;;\n'
                '  *) exit 0 ;;\n'
                'esac\n',
                encoding='utf-8',
            )
            gh.chmod(0o755)
            env = dict(
                os.environ,
                HOME=str(home),
                FAKE=str(fake),
                FLEET_WATCH_CONFIG=str(tmp_path / 'missing-config.json'),
                PATH=f'{bin_dir}{os.pathsep}{os.environ["PATH"]}',
            )
            return subprocess.run(
                ['bash', str(self.gate_script), '--repo', 'acme/app', '--issue', '100', '--add-label', 'ready-for-agent'],
                cwd=tmp,
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )

    def test_fleet_watch_check_overlap_and_label_gate_agree(self):
        for label, path_a, path_b, expected in self.CASES:
            with self.subTest(case=label):
                # 1. overlap_paths.py CLI meet
                cli_res = subprocess.run(
                    [sys.executable, str(self.overlap_py), 'meet', path_a, path_b],
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(cli_res.returncode == 0, expected, (label, 'cli'))

                # 2. fleet-watch.py _paths_meet & cross_pass_overlap_blocker
                self.assertEqual(self.fw._paths_meet(path_a, path_b), expected, (label, 'fw._paths_meet'))
                row_a = {'number': 100, 'body': allowed_body(path_a), 'labels': [{'name': 'ready-for-agent'}]}
                row_b = {'number': 101, 'body': allowed_body(path_b), 'labels': [{'name': 'status:進行中'}]}
                blocker = self.fw.cross_pass_overlap_blocker('acme/app', row_a, claimed_issues=[row_b], pr_rows=[])
                self.assertEqual(blocker is not None, expected, (label, 'fw.cross_pass_overlap_blocker'))

                # 3. check-issue-overlap.sh
                sh_res = run_overlap(allowed_body(path_a), inflight=[{'number': 101, 'body': allowed_body(path_b)}])
                self.assertEqual(sh_res.returncode == 1, expected, (label, 'check-issue-overlap.sh', sh_res.stderr))

                # 4. issue-label-gate.sh (against open ready-for-agent issue #101)
                gate_res = self._run_label_gate_overlap(path_a, path_b)
                if expected:
                    self.assertEqual(gate_res.returncode, 1, (label, 'issue-label-gate.sh expected overlap', gate_res.stdout, gate_res.stderr))
                    self.assertIn('overlaps #101', gate_res.stderr, (label, gate_res.stderr))
                else:
                    self.assertNotIn('overlaps #101', gate_res.stderr, (label, gate_res.stderr))

    def test_large_pr_and_issue_lists_avoid_env_arg_max_and_missing_lib_reports_error(self):
        # >200 KB JSON payload (exceeds Linux 128 KB single-env-var limit) must succeed via temp files, not env vars.
        big_pad = 'x' * 12000
        big_prs = [
            {'number': 200 + i, 'body': f'Closes #{900 + i}\n{big_pad}', 'files': [{'path': f'src/unrelated_{i}.py'}]}
            for i in range(20)
        ]
        res = run_overlap(allowed_body('src/target.py'), prs=big_prs)
        self.assertEqual(res.returncode, 0, res.stderr)

        # changelog.d/* wildcard is treated as shared, while exact fragment collision still blocks.
        wild = run_overlap(allowed_body('changelog.d/*', 'src/a.py'), prs=[{'number': 7, 'body': '', 'files': [{'path': 'changelog.d/7-other.md'}]}])
        self.assertEqual(wild.returncode, 0, wild.stderr)

        # Copied script without lib/overlap_paths.py exits 2 with "check could not run", never lying about overlaps.
        with tempfile.TemporaryDirectory() as tmp:
            copied = Path(tmp) / 'check-issue-overlap.sh'
            copied.write_text(SCRIPT.read_text(encoding='utf-8'), encoding='utf-8')
            r = subprocess.run(['bash', str(copied), '100'], capture_output=True, text=True, check=False)
            self.assertEqual(r.returncode, 2, r.stderr)
            self.assertIn('check could not run', r.stderr)
            self.assertNotIn('overlap found', r.stderr)


class UncaughtPythonErrorTests(unittest.TestCase):
    """#3638: an uncaught error in the Python step exits 2 (could not run), never 1 (overlap)."""

    def test_uncaught_error_in_inflight_exits_2_with_could_not_run(self):
        r = run_overlap(
            allowed_body('script/alpha.sh'),
            inflight=[{'number': 'not-a-number', 'body': allowed_body('script/alpha.sh')}],
        )
        self.assertEqual(r.returncode, 2, msg=r.stderr)
        self.assertIn('check could not run', r.stderr)
        self.assertNotIn('overlap found', r.stderr)

    def test_uncaught_error_in_prs_exits_2_with_could_not_run(self):
        r = run_overlap(
            allowed_body('script/alpha.sh'),
            prs=[{'number': 'not-a-number', 'body': 'Closes #1', 'files': [{'path': 'script/alpha.sh'}]}],
        )
        self.assertEqual(r.returncode, 2, msg=r.stderr)
        self.assertIn('check could not run', r.stderr)
        self.assertNotIn('overlap found', r.stderr)

    def test_uncaught_error_after_partial_overlap_exits_2_not_1(self):
        r = run_overlap(
            allowed_body('script/alpha.sh'),
            inflight=[
                {'number': 101, 'body': allowed_body('script/alpha.sh')},
                {'number': 'not-a-number', 'body': allowed_body('script/beta.sh')},
            ],
        )
        self.assertEqual(r.returncode, 2, msg=r.stderr)
        self.assertIn('check could not run', r.stderr)
        self.assertNotIn('overlap found', r.stderr)

    def test_real_overlap_still_exits_1_with_overlap_lines(self):
        r = run_overlap(
            allowed_body('script/alpha.sh'),
            inflight=[{'number': 101, 'body': allowed_body('script/alpha.sh')}],
        )
        self.assertEqual(r.returncode, 1, msg=r.stderr)
        self.assertIn('overlap: script/alpha.sh', r.stderr)
        self.assertIn('overlap found', r.stderr)
        self.assertNotIn('check could not run', r.stderr)


if __name__ == '__main__':
    unittest.main()
