"""#3673: Clean trunk rebase patch-id carry for fleet-watch.py (Verdict) and pr-review.sh (Review).

Covers:
1. fleet-watch.py: clean rebase matching git patch-id --stable (zero blank commits, no uncovered FAIL) carries
   Verdict: PASS / PASS+NOTES and skips spawning a redundant qa-sdet verifier in babysit_pass.
2. pr-review.sh: clean rebase matching an existing Strong cross-family Review: PASS preserves reviewer model
   and strength metadata without re-calling Claude, and fleet-watch.py size_m_backend accepts it.
3. Negative paths (both scripts): code-editing rebase (different patch-id), empty commit, whitespace-only
   commit, and uncovered FAIL all refuse carry and require fresh Review and Verdict.
"""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FW_PATH = ROOT / 'script' / 'fleet-watch.py'
PR_REVIEW_PATH = ROOT / 'script' / 'pr-review.sh'

spec = importlib.util.spec_from_file_location('fleet_watch_rebase_carry', FW_PATH)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

REPO = 'owner/app'
NOW = 1_750_000_000.0
BUILDER_BODY = (
    '## Self-check\n'
    '```\n'
    'bash script/checks-local.sh\n'
    '```\n'
    '3 passed\n\n'
    'Closes #41\n'
    'Builder: agent=antigravity model=gemini-4-neon-high\n'
)


def _git(repo_dir: Path, *args: str, input_bytes: bytes | None = None) -> str:
    proc = subprocess.run(
        ['git', '-C', str(repo_dir), *args],
        input=input_bytes,
        capture_output=True,
        check=True,
    )
    return proc.stdout.decode('utf-8', errors='replace').strip()


def _diff_bytes(repo_dir: Path, base: str, head: str) -> bytes:
    return subprocess.run(
        ['git', '-C', str(repo_dir), 'diff', f'{base}..{head}'],
        capture_output=True,
        check=True,
    ).stdout


def _patch_id(diff: bytes, mode: str = '--stable') -> str:
    out = subprocess.run(
        ['git', 'patch-id', mode],
        input=diff,
        capture_output=True,
        check=True,
    ).stdout.decode('utf-8', errors='replace').split()
    return out[0] if out else ''


def _build_rebase_fixture(root: Path) -> dict[str, object]:
    """Create a real git repo with clean rebase, edited rebase, empty commit, and whitespace-only commit."""
    repo = root / 'repo'
    repo.mkdir()
    _git(repo, 'init', '-b', 'main')
    _git(repo, 'config', 'user.name', 'Test User')
    _git(repo, 'config', 'user.email', 'test@example.com')

    (repo / 'src' / 'lib').mkdir(parents=True)
    # Put 20 lines in parse.ts so a main edit at the top shifts hunk line numbers without conflicting.
    base_lines = [f'// header {i}' for i in range(1, 15)] + [
        'export function parse(v: string): number {',
        '  return Number(v);',
        '}',
    ]
    (repo / 'src' / 'lib' / 'parse.ts').write_text('\n'.join(base_lines) + '\n', encoding='utf-8')
    (repo / 'src' / 'lib' / 'other.ts').write_text('export const other = 1;\n', encoding='utf-8')
    _git(repo, 'add', '.')
    _git(repo, 'commit', '-m', 'init main')
    m1 = _git(repo, 'rev-parse', 'HEAD')

    # Feature branch commit H0 (earlier failed head) then H1 (reviewed & verified head).
    _git(repo, 'checkout', '-b', 'feat')
    h0_lines = base_lines[:-2] + ['  return Number(v.trim());', '}']
    (repo / 'src' / 'lib' / 'parse.ts').write_text('\n'.join(h0_lines) + '\n', encoding='utf-8')
    _git(repo, 'commit', '-am', 'feat draft')
    h0 = _git(repo, 'rev-parse', 'HEAD')

    _git(repo, 'checkout', '-B', 'feat-clean', m1)
    h1_lines = base_lines[:-2] + [
        '  const cleaned = v.trim();',
        '  return cleaned ? Number(cleaned) : 0;',
        '}',
    ]
    (repo / 'src' / 'lib' / 'parse.ts').write_text('\n'.join(h1_lines) + '\n', encoding='utf-8')
    _git(repo, 'commit', '-am', 'feat parse clean')
    h1 = _git(repo, 'rev-parse', 'HEAD')

    # Advance main with both an unrelated file change and a top-of-file header line shift.
    _git(repo, 'checkout', 'main')
    (repo / 'src' / 'lib' / 'other.ts').write_text('export const other = 2;\n', encoding='utf-8')
    shifted_main = ['// trunk shift 1', '// trunk shift 2'] + base_lines
    (repo / 'src' / 'lib' / 'parse.ts').write_text('\n'.join(shifted_main) + '\n', encoding='utf-8')
    _git(repo, 'commit', '-am', 'advance main')
    m2 = _git(repo, 'rev-parse', 'HEAD')

    # 1. Clean trunk rebase onto M2 (line numbers shifted, zero diff edit, zero blank commits).
    _git(repo, 'checkout', '-b', 'rebased-clean', h1)
    _git(repo, 'rebase', 'main')
    h2_clean = _git(repo, 'rev-parse', 'HEAD')

    # 2. Rebase with a code edit (different patch-id).
    _git(repo, 'checkout', '-b', 'rebased-edited', h2_clean)
    edited = (repo / 'src' / 'lib' / 'parse.ts').read_text(encoding='utf-8').replace('? Number(cleaned) : 0', '? Number(cleaned) : -1')
    (repo / 'src' / 'lib' / 'parse.ts').write_text(edited, encoding='utf-8')
    _git(repo, 'commit', '--amend', '--no-edit', '-a')
    h2_edited = _git(repo, 'rev-parse', 'HEAD')

    # 3. Clean rebase + empty commit (same patch-id, blank commit).
    _git(repo, 'checkout', '-b', 'rebased-empty', h2_clean)
    _git(repo, 'commit', '--allow-empty', '-m', 'empty trigger')
    h2_empty = _git(repo, 'rev-parse', 'HEAD')

    # 4. Clean rebase + whitespace-only commit (same stable patch-id, whitespace-only commit).
    _git(repo, 'checkout', '-b', 'rebased-ws', h2_clean)
    ws_text = (repo / 'src' / 'lib' / 'parse.ts').read_text(encoding='utf-8').replace(
        '  return cleaned ? Number(cleaned) : 0;',
        '  return  cleaned ? Number(cleaned) : 0;   ',
    )
    (repo / 'src' / 'lib' / 'parse.ts').write_text(ws_text, encoding='utf-8')
    _git(repo, 'commit', '-am', 'whitespace only')
    h2_ws = _git(repo, 'rev-parse', 'HEAD')

    _git(repo, 'checkout', 'main')

    diff_h1 = _diff_bytes(repo, m1, h1)
    return {
        'repo': repo,
        'm1': m1,
        'm2': m2,
        'h0': h0,
        'h1': h1,
        'h2_clean': h2_clean,
        'h2_edited': h2_edited,
        'h2_empty': h2_empty,
        'h2_ws': h2_ws,
        'diff_h1': diff_h1,
        'pid_h1_verbatim': _patch_id(diff_h1, '--verbatim'),
        'pid_h1_stable': _patch_id(diff_h1, '--stable'),
    }


def _pr_row(head: str, comments: list[dict], *, body: str = BUILDER_BODY, number: int = 77) -> dict:
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': head,
        'headRefName': 'feat-clean',
        'mergeable': 'MERGEABLE',
        'mergeStateStatus': 'CLEAN',
        'labels': [],
        'body': body,
        'files': [{'path': 'src/lib/parse.ts', 'additions': 2, 'deletions': 1}],
        'statusCheckRollup': [
            {'name': 'Checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True},
        ],
        'comments': comments,
    }


def _babysit_config(repo_root: Path) -> dict:
    return {
        'issue_scan': {
            'enabled': True,
            'repos': [REPO],
            'run': 'run_1',
            'from_terminal': 'term_1',
            'host': 'local',
            'agent': 'claude',
            'model': 'opus',
            'repo_roots': {REPO: str(repo_root)},
        },
        'host_caps': {'local': 4},
        'work_order': None,
    }


class FleetWatchRebaseVerdictCarryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._tmp = tempfile.TemporaryDirectory()
        cls.fx = _build_rebase_fixture(Path(cls._tmp.name))

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tmp.cleanup()

    def _run_babysit(self, pr_row: dict) -> tuple[list[str], list[list[str]]]:
        repo_root = self.fx['repo']
        config = _babysit_config(repo_root)
        state: dict = {}
        starts: list[list[str]] = []

        def fake_start(cmd):
            starts.append(list(cmd))
            return fw.BabysitStartResult(0, '', 'ctx_new_verifier')

        _notices, lines, _log_bits = fw.babysit_pass(
            config,
            state,
            workers=[],
            pr_fetch=lambda _repo: [pr_row],
            start_worker=fake_start,
            pick=lambda *args, **kwargs: {'selected': {'provider': 'claude', 'model': 'opus'}},
            owner_check=lambda *args, **kwargs: None,
            now=NOW,
            runner_fetch=lambda _repo: {'runners': [{'status': 'online', 'labels': [{'name': 'review'}]}]},
        )
        return lines, starts

    def test_clean_rebase_verdict_pass_carries_and_skips_qa_sdet_dispatch(self) -> None:
        h1, h2 = self.fx['h1'], self.fx['h2_clean']
        repo = str(self.fx['repo'])
        pr = _pr_row(h2, [
            {'body': f'Checks: PASS head={h1}', 'createdAt': '2027-01-02T01:00:00Z'},
            {'body': f'Review: PASS head={h1} model=fable', 'createdAt': '2027-01-02T01:01:00Z'},
            {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
            {'body': f'Checks: PASS head={h2}', 'createdAt': '2027-01-02T02:00:00Z'},
            {'body': f'Review: PASS head={h2} model=fable', 'createdAt': '2027-01-02T02:01:00Z'},
        ])
        self.assertTrue(fw.pr_verdict_valid_for_head(pr, repo_root=repo))
        self.assertEqual(fw.classify_open_pr(pr, repo=REPO, repo_root=repo), 'ready')
        lines, starts = self._run_babysit(pr)
        self.assertEqual(starts, [], f'clean rebase must not dispatch redundant qa-sdet; lines={lines}')
        self.assertTrue(any('skip ready' in line for line in lines), lines)

    def test_clean_rebase_verdict_pass_notes_carries_and_skips_qa_sdet_dispatch(self) -> None:
        h1, h2 = self.fx['h1'], self.fx['h2_clean']
        repo = str(self.fx['repo'])
        pr = _pr_row(h2, [
            {'body': f'Verdict: PASS+NOTES head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus\n\nNotes:\n- non-blocking note verified safe: checked', 'createdAt': '2027-01-02T01:05:00Z'},
            {'body': f'Checks: PASS head={h2}', 'createdAt': '2027-01-02T02:00:00Z'},
            {'body': f'Review: PASS head={h2} model=fable', 'createdAt': '2027-01-02T02:01:00Z'},
        ])
        self.assertTrue(fw.pr_verdict_valid_for_head(pr, repo_root=repo))
        lines, starts = self._run_babysit(pr)
        self.assertEqual(starts, [], f'PASS+NOTES clean rebase must not dispatch redundant qa-sdet; lines={lines}')

    def test_clean_rebase_after_covered_earlier_verdict_fail_carries(self) -> None:
        h0, h1, h2 = self.fx['h0'], self.fx['h1'], self.fx['h2_clean']
        repo = str(self.fx['repo'])
        pr = _pr_row(h2, [
            {'body': f'Verdict: FAIL head={h0} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T00:30:00Z'},
            {'body': f'Review: PASS head={h1} model=fable', 'createdAt': '2027-01-02T01:00:00Z'},
            {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
            {'body': f'Checks: PASS head={h2}', 'createdAt': '2027-01-02T02:00:00Z'},
            {'body': f'Review: PASS head={h2} model=fable', 'createdAt': '2027-01-02T02:01:00Z'},
        ])
        self.assertTrue(fw.pr_verdict_valid_for_head(pr, repo_root=repo))
        lines, starts = self._run_babysit(pr)
        self.assertEqual(starts, [], f'covered earlier FAIL must not block clean carry; lines={lines}')

    def test_negative_code_edit_rebase_refuses_carry_and_dispatches_qa_sdet(self) -> None:
        h1, h_edit = self.fx['h1'], self.fx['h2_edited']
        repo = str(self.fx['repo'])
        pr = _pr_row(h_edit, [
            {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
            {'body': f'Checks: PASS head={h_edit}', 'createdAt': '2027-01-02T02:00:00Z'},
            {'body': f'Review: PASS head={h_edit} model=fable', 'createdAt': '2027-01-02T02:01:00Z'},
        ])
        self.assertNotEqual(fw._git_patch_id(repo, h1), fw._git_patch_id(repo, h_edit))
        self.assertFalse(fw.pr_verdict_valid_for_head(pr, repo_root=repo))
        self.assertEqual(fw.classify_open_pr(pr, repo=REPO, repo_root=repo), 'waiting')
        lines, starts = self._run_babysit(pr)
        self.assertEqual(len(starts), 1, f'code-editing rebase must dispatch fresh qa-sdet; lines={lines}')

    def test_negative_empty_commit_rebase_refuses_carry_and_dispatches_qa_sdet(self) -> None:
        h1, h_empty = self.fx['h1'], self.fx['h2_empty']
        repo = str(self.fx['repo'])
        # Stable patch-id matches across empty commit, proving blank_commit check is what blocks carry.
        self.assertEqual(fw._git_patch_id(repo, h1), fw._git_patch_id(repo, h_empty))
        pr = _pr_row(h_empty, [
            {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
            {'body': f'Checks: PASS head={h_empty}', 'createdAt': '2027-01-02T02:00:00Z'},
            {'body': f'Review: PASS head={h_empty} model=fable', 'createdAt': '2027-01-02T02:01:00Z'},
        ])
        self.assertFalse(fw.pr_verdict_valid_for_head(pr, repo_root=repo))
        self.assertEqual(fw.classify_open_pr(pr, repo=REPO, repo_root=repo), 'waiting')
        lines, starts = self._run_babysit(pr)
        self.assertEqual(len(starts), 1, f'empty commit rebase must dispatch fresh qa-sdet; lines={lines}')

    def test_negative_whitespace_only_commit_rebase_refuses_carry_and_dispatches_qa_sdet(self) -> None:
        h1, h_ws = self.fx['h1'], self.fx['h2_ws']
        repo = str(self.fx['repo'])
        self.assertEqual(fw._git_patch_id(repo, h1), fw._git_patch_id(repo, h_ws))
        pr = _pr_row(h_ws, [
            {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
            {'body': f'Checks: PASS head={h_ws}', 'createdAt': '2027-01-02T02:00:00Z'},
            {'body': f'Review: PASS head={h_ws} model=fable', 'createdAt': '2027-01-02T02:01:00Z'},
        ])
        self.assertFalse(fw.pr_verdict_valid_for_head(pr, repo_root=repo))
        self.assertEqual(fw.classify_open_pr(pr, repo=REPO, repo_root=repo), 'waiting')
        lines, starts = self._run_babysit(pr)
        self.assertEqual(len(starts), 1, f'whitespace-only commit rebase must dispatch fresh qa-sdet; lines={lines}')

    def test_negative_uncovered_fail_refuses_carry(self) -> None:
        h1, h2 = self.fx['h1'], self.fx['h2_clean']
        repo = str(self.fx['repo'])
        cases = [
            ('uncovered qa Verdict FAIL', [
                {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
                {'body': f'Verdict: FAIL head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:10:00Z'},
                {'body': f'Checks: PASS head={h2}', 'createdAt': '2027-01-02T02:00:00Z'},
                {'body': f'Review: PASS head={h2} model=fable', 'createdAt': '2027-01-02T02:01:00Z'},
            ]),
            ('uncovered role Verdict FAIL', [
                {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
                {'body': f'Verdict: FAIL head={h1} verifier=ctx_s author=ctx_a agent=claude model=opus role=secops-finops', 'createdAt': '2027-01-02T01:10:00Z'},
                {'body': f'Checks: PASS head={h2}', 'createdAt': '2027-01-02T02:00:00Z'},
                {'body': f'Review: PASS head={h2} model=fable', 'createdAt': '2027-01-02T02:01:00Z'},
            ]),
            ('uncovered Review FAIL at verdict head', [
                {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
                {'body': f'Review: FAIL head={h1} model=fable', 'createdAt': '2027-01-02T01:10:00Z'},
                {'body': f'Checks: PASS head={h2}', 'createdAt': '2027-01-02T02:00:00Z'},
            ]),
            ('uncovered Review FAIL not cleared by model=none PASS', [
                {'body': f'Verdict: PASS head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus', 'createdAt': '2027-01-02T01:05:00Z'},
                {'body': f'Review: FAIL head={h1} model=fable', 'createdAt': '2027-01-02T01:10:00Z'},
                {'body': f'Checks: PASS head={h2}', 'createdAt': '2027-01-02T02:00:00Z'},
                {'body': f'Review: PASS head={h2} model=none', 'createdAt': '2027-01-02T02:01:00Z'},
            ]),
        ]
        for label, comments in cases:
            with self.subTest(label=label):
                pr = _pr_row(h2, comments)
                self.assertFalse(fw.pr_verdict_valid_for_head(pr, repo_root=repo), label)
                self.assertNotEqual(fw.classify_open_pr(pr, repo=REPO, repo_root=repo), 'ready', label)


class PrReviewRebaseCarryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._tmp = tempfile.TemporaryDirectory()
        cls.tmp_path = Path(cls._tmp.name)
        cls.fx = _build_rebase_fixture(cls.tmp_path)
        cls.bin_dir = cls.tmp_path / 'bin'
        cls.bin_dir.mkdir()
        cls._install_fakes()

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tmp.cleanup()

    @classmethod
    def _write_exec(cls, path: Path, content: str) -> None:
        path.write_text(content, encoding='utf-8')
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    @classmethod
    def _install_fakes(cls) -> None:
        cls._write_exec(cls.bin_dir / 'gh', '''#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  repo) echo "owner/app" ;;
  pr)
    case "$2" in
      view)
        jq -nc \
          --arg oid "$FAKE_HEAD" \
          --arg body "$(cat "$FAKE_DIR/pr-body")" \
          --argjson labels "$(cat "$FAKE_DIR/pr-labels")" \
          --argjson commits "$(cat "$FAKE_DIR/pr-commits")" \
          '{headRefOid:$oid,headRefName:"feat-clean",state:"OPEN",title:"feat(parse): handle empty",body:$body,labels:$labels,closingIssuesReferences:[{number:41}],commits:$commits}'
        ;;
      diff) cat "$FAKE_DIR/diff.patch" ;;
      comment) cp "${@: -1}" "$FAKE_DIR/posted.md" ;;
      edit) : ;;
    esac
    ;;
  issue)
    cat "$FAKE_DIR/issue.json"
    ;;
  api)
    if [[ "$2" == "user" ]]; then
      echo "reviewer"
    elif [[ "$*" == *"/issues/"*"/comments"* ]]; then
      cat "$FAKE_DIR/comments.json"
    elif [[ "$*" == *"/pulls/"*"/files"* ]]; then
      echo '[{"filename":"src/lib/parse.ts","additions":2,"deletions":1}]'
    elif [[ "$*" == *"/commits/"* ]]; then
      oid=${2##*/}
      if [ -f "$FAKE_DIR/commit-${oid}.json" ]; then
        cat "$FAKE_DIR/commit-${oid}.json"
      else
        exit 1
      fi
    elif [[ "$*" == *"/statuses/"* ]]; then
      echo "$*" >> "$FAKE_DIR/statuses.log"
    else
      tar -czf - -T /dev/null
    fi
    ;;
esac
''')
        cls._write_exec(cls.bin_dir / 'claude', '''#!/usr/bin/env bash
if [ "${1:-}" = "auth" ] && [ "${2:-}" = "status" ]; then
  echo '{"loggedIn":true}'
  exit 0
fi
echo "$*" >> "$FAKE_DIR/claude.calls"
printf 'Review: PASS\nFresh review ok.\n'
''')
        cls._write_exec(cls.bin_dir / 'review-usage-gate', '''#!/usr/bin/env bash
printf '{"selected":{"provider":"claude","model":"fable","cli_args":["--model","fable","--effort","high"]}}\n'
''')

    def _run_pr_review(
        self,
        head: str,
        base: str,
        comments: list[str],
        *,
        pr_body: str = BUILDER_BODY,
        pr_labels: list[dict] | None = None,
        issue_labels: list[dict] | None = None,
        use_local_repo: bool = True,
        api_commits: dict[str, str] | None = None,
    ) -> tuple[int, str, str, str, bool]:
        run_dir = Path(tempfile.mkdtemp(dir=self.tmp_path))
        try:
            (run_dir / 'pr-body').write_text(pr_body, encoding='utf-8')
            (run_dir / 'pr-labels').write_text(json.dumps(pr_labels or []), encoding='utf-8')
            (run_dir / 'issue.json').write_text(
                json.dumps({'number': 41, 'title': 'Parse empty', 'labels': issue_labels if issue_labels is not None else [{'name': 'size:M'}], 'body': '## Task\nParse it.\n'}),
                encoding='utf-8',
            )
            commit_oids = _git(self.fx['repo'], 'rev-list', '--reverse', f'{base}..{head}').splitlines()
            (run_dir / 'pr-commits').write_text(json.dumps([{'oid': c} for c in commit_oids if c]), encoding='utf-8')
            for oid, payload in (api_commits or {}).items():
                (run_dir / f'commit-{oid}.json').write_text(payload, encoding='utf-8')
            (run_dir / 'diff.patch').write_bytes(_diff_bytes(self.fx['repo'], base, head))
            comment_objs = [
                {
                    'id': idx + 1,
                    'user': {'login': 'reviewer'},
                    'body': body,
                    'created_at': f'2027-01-02T01:{idx:02d}:00Z',
                    'updated_at': f'2027-01-02T01:{idx:02d}:00Z',
                    'minimized': None,
                }
                for idx, body in enumerate(comments)
            ]
            (run_dir / 'comments.json').write_text(json.dumps(comment_objs), encoding='utf-8')
            (run_dir / 'fw-config.json').write_text('{}', encoding='utf-8')

            env = os.environ.copy()
            env.update({
                'PATH': f'{self.bin_dir}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin',
                'FAKE_DIR': str(run_dir),
                'FAKE_HEAD': head,
                'GITHUB_REPOSITORY': REPO,
                'REVIEW_USAGE_GATE': str(self.bin_dir / 'review-usage-gate'),
                'FLEET_WATCH_CONFIG': str(run_dir / 'fw-config.json'),
                'PR_REVIEW_NO_TELEMETRY': '1',
            })
            if use_local_repo:
                env['PR_REVIEW_REPO_ROOT'] = str(self.fx['repo'])
            else:
                env.pop('PR_REVIEW_REPO_ROOT', None)
            env.pop('FLEET_WATCH_STATE', None)
            env.pop('PR_REVIEW_REMOTE_HOSTS', None)

            proc = subprocess.run(
                ['bash', str(PR_REVIEW_PATH), '77', head],
                env=env,
                cwd=str(run_dir),
                capture_output=True,
                text=True,
                timeout=60,
            )
            posted = (run_dir / 'posted.md').read_text(encoding='utf-8').strip() if (run_dir / 'posted.md').exists() else ''
            called_claude = (run_dir / 'claude.calls').exists()
            return proc.returncode, proc.stdout, proc.stderr, posted, called_claude
        finally:
            shutil.rmtree(run_dir, ignore_errors=True)

    def test_size_m_backend_clean_rebase_carries_strong_cross_family_without_calling_claude(self) -> None:
        h1, h2, m2 = self.fx['h1'], self.fx['h2_clean'], self.fx['m2']
        pid_v = self.fx['pid_h1_verbatim']
        rc, _out, err, posted, called = self._run_pr_review(
            h2, m2, [f'Review: PASS head={h1} model=fable patch={pid_v}'],
        )
        self.assertEqual(rc, 0, err)
        self.assertFalse(called, f'clean trunk rebase must not re-call Claude; posted={posted!r} err={err}')
        self.assertIn(f'Review: PASS head={h2} model=fable patch={pid_v}', posted)
        self.assertIn(f'carried_from={h1}', posted)
        self.assertIn('strength=strong', posted)

        # Downstream fleet-watch.py size_m_backend_no_verifier accepts the carried Strong cross-family PASS.
        pr = _pr_row(h2, [
            {'body': f'Checks: PASS head={h2}', 'createdAt': '2027-01-02T02:00:00Z'},
            {'body': posted, 'createdAt': '2027-01-02T02:01:00Z'},
        ])
        self.assertTrue(
            fw.size_m_backend_no_verifier(REPO, pr, issue_of=lambda _r, _n: (['size:M'], '## Task\nParse it.\n')),
            f'fleet-watch must recognize carried Strong cross-family Review: PASS ({posted!r})',
        )

    def test_size_m_backend_clean_rebase_carries_with_stable_patch_id(self) -> None:
        h1, h2, m2 = self.fx['h1'], self.fx['h2_clean'], self.fx['m2']
        pid_s = self.fx['pid_h1_stable']
        rc, _out, err, posted, called = self._run_pr_review(
            h2, m2, [f'Review: PASS head={h1} model=fable patch={pid_s}'],
        )
        self.assertEqual(rc, 0, err)
        self.assertFalse(called, f'clean rebase matching git patch-id --stable must carry without Claude; err={err}')
        self.assertIn(f'Review: PASS head={h2} model=fable ', posted)
        self.assertIn('strength=strong', posted)

    def test_size_m_backend_refuses_carry_for_non_strong_or_same_family_prior_pass(self) -> None:
        h1, h2, m2 = self.fx['h1'], self.fx['h2_clean'], self.fx['m2']
        pid_v = self.fx['pid_h1_verbatim']
        # Non-Strong model (sonnet) on size:M backend -> must call Claude.
        rc, _out, err, _posted, called = self._run_pr_review(
            h2, m2, [f'Review: PASS head={h1} model=sonnet patch={pid_v}'],
        )
        self.assertEqual(rc, 0, err)
        self.assertTrue(called, 'non-Strong prior PASS must not carry on size:M backend')

        # Same-family Strong model (fable on Claude builder) -> must call Claude.
        claude_body = BUILDER_BODY.replace('agent=antigravity model=gemini-4-neon-high', 'agent=claude model=opus')
        rc, _out, err, _posted, called = self._run_pr_review(
            h2, m2, [f'Review: PASS head={h1} model=fable patch={pid_v}'],
            pr_body=claude_body,
        )
        self.assertEqual(rc, 0, err)
        self.assertTrue(called, 'same-family Strong prior PASS must not carry on size:M backend')

    def test_negative_code_edit_rebase_refuses_carry_and_calls_claude(self) -> None:
        h1, h_edit, m2 = self.fx['h1'], self.fx['h2_edited'], self.fx['m2']
        pid_v = self.fx['pid_h1_verbatim']
        rc, _out, err, posted, called = self._run_pr_review(
            h_edit, m2, [f'Review: PASS head={h1} model=fable patch={pid_v}'],
        )
        self.assertEqual(rc, 0, err)
        self.assertTrue(called, 'code-editing rebase must refuse carry and run fresh Claude review')
        self.assertNotIn('carried_from=', posted)

    def test_negative_empty_commit_rebase_refuses_carry_and_calls_claude(self) -> None:
        h1, h_empty, m2 = self.fx['h1'], self.fx['h2_empty'], self.fx['m2']
        pid_v = self.fx['pid_h1_verbatim']
        rc, _out, err, posted, called = self._run_pr_review(
            h_empty, m2, [f'Review: PASS head={h1} model=fable patch={pid_v}'],
        )
        self.assertEqual(rc, 0, err)
        self.assertTrue(called, 'empty commit rebase must refuse carry and run fresh Claude review')
        self.assertNotIn('carried_from=', posted)

    def test_negative_whitespace_only_commit_rebase_refuses_carry_and_calls_claude(self) -> None:
        h1, h_ws, m2 = self.fx['h1'], self.fx['h2_ws'], self.fx['m2']
        pid_s = self.fx['pid_h1_stable']
        rc, _out, err, posted, called = self._run_pr_review(
            h_ws, m2, [f'Review: PASS head={h1} model=fable patch={pid_s}'],
        )
        self.assertEqual(rc, 0, err)
        self.assertTrue(called, 'whitespace-only commit rebase must refuse carry and run fresh Claude review')
        self.assertNotIn('carried_from=', posted)

    def test_negative_uncovered_fail_refuses_carry_and_calls_claude(self) -> None:
        h1, h2, m2 = self.fx['h1'], self.fx['h2_clean'], self.fx['m2']
        pid_v = self.fx['pid_h1_verbatim']
        for label, comments in (
            ('Review FAIL after PASS', [
                f'Review: PASS head={h1} model=fable patch={pid_v}',
                f'Review: FAIL head={h1} model=fable\nClass: mechanical agent=claude\nfix bug',
            ]),
            ('Uncovered Verdict FAIL before Review PASS', [
                f'Verdict: FAIL head={h1} verifier=ctx_v author=ctx_a agent=claude model=opus',
                f'Review: PASS head={h1} model=fable patch={pid_v}',
            ]),
        ):
            with self.subTest(label=label):
                rc, _out, err, posted, called = self._run_pr_review(h2, m2, comments)
                self.assertEqual(rc, 0, err)
                self.assertTrue(called, f'{label}: must refuse carry and run fresh Claude review')
                self.assertNotIn('carried_from=', posted)

    def test_api_fallback_no_clone_carries_clean_and_fails_closed_on_large_whitespace_or_error(self) -> None:
        h1, h2, h_empty, m2 = self.fx['h1'], self.fx['h2_clean'], self.fx['h2_empty'], self.fx['m2']
        pid_v = self.fx['pid_h1_verbatim']

        # Clean rebase without a local clone: API returns non-whitespace patch -> carries without calling Claude.
        clean_json = json.dumps({
            'parents': [{'sha': m2}],
            'files': [{'filename': 'src/lib/parse.ts', 'patch': '@@ -1,2 +1,2 @@\n-  return Number(v);\n+  return v ? Number(v) : 0;'}],
        })
        rc, _out, err, posted, called = self._run_pr_review(
            h2, m2, [f'Review: PASS head={h1} model=fable patch={pid_v}'],
            use_local_repo=False,
            api_commits={h2: clean_json},
        )
        self.assertEqual(rc, 0, err)
        self.assertFalse(called, f'API fallback clean rebase must carry without Claude; err={err}')
        self.assertIn(f'Review: PASS head={h2} model=fable patch={pid_v}', posted)

        # Oversized (>200 KB) whitespace-only commit JSON must NOT fail open via E2BIG.
        big_ws_patch = '@@ -1,2000 +1,2000 @@\n' + ('-const x = 1;\n+  const x = 1;  \n' * 7000)
        big_ws_json = json.dumps({
            'parents': [{'sha': h2}],
            'files': [{'filename': 'src/lib/parse.ts', 'patch': big_ws_patch}],
        })
        self.assertGreater(len(big_ws_json), 200_000)
        rc, _out, err, posted, called = self._run_pr_review(
            h_empty, m2, [f'Review: PASS head={h1} model=fable patch={pid_v}'],
            use_local_repo=False,
            api_commits={h2: clean_json, h_empty: big_ws_json},
        )
        self.assertEqual(rc, 0, err)
        self.assertTrue(called, 'oversized whitespace-only commit JSON in API fallback must refuse carry')
        self.assertNotIn('carried_from=', posted)

        # Omitted patch or invalid JSON or API error must fail closed (refuse carry).
        for label, bad_payload in (
            ('omitted patch', json.dumps({'parents': [{'sha': m2}], 'files': [{'filename': 'src/lib/parse.ts'}]})),
            ('empty files', json.dumps({'parents': [{'sha': m2}], 'files': []})),
            ('invalid json', '{not-json'),
        ):
            with self.subTest(label=label):
                rc, _out, err, posted, called = self._run_pr_review(
                    h2, m2, [f'Review: PASS head={h1} model=fable patch={pid_v}'],
                    use_local_repo=False,
                    api_commits={h2: bad_payload},
                )
                self.assertEqual(rc, 0, err)
                self.assertTrue(called, f'API fallback {label} must fail closed and run fresh Claude review')
                self.assertNotIn('carried_from=', posted)


if __name__ == '__main__':
    unittest.main()
