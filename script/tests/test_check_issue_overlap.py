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


if __name__ == '__main__':
    unittest.main()
