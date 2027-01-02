"""#3665 (owner policy 2027-01-02): strict P0-P3 priority-first queue order across all repos,
refuse_before_dotfiles same-or-lower priority guard, retirement of Job 1d Review-note auto-mining,
and Reinforced Option B (1A 2A 3A) PM gate docs."""
import http.server
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parents[2]
FW_PATH = ROOT / 'script/fleet-watch.py'
STARTUP_PATH = ROOT / 'script/worker-startup.sh'
spec = importlib.util.spec_from_file_location('fleet_watch_priority_first', FW_PATH)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

DOT = 'owner/dotfiles'
APP_A = 'owner/project-a'
APP_B = 'owner/project-b'
NOW = 1_800_000_000.0

ARCH_PM = ROOT / 'templates/agent-team/.claude/agents/architect-pm.md'
ARCH_PM_WORK = ROOT / 'templates/agent-team/docs/agents/architect-pm-work.md'
TEAM_MD = ROOT / 'templates/agent-team/docs/agents/team.md'
REFILL_BRIEF = ROOT / 'templates/agent-team/docs/agents/backlog-refill-brief.md'
ELON_DISPATCH = ROOT / 'templates/agent-team/docs/agents/elon-dispatch.md'
ELON_AGENT = ROOT / 'templates/agent-team/.claude/agents/elon.md'
ELON_SKILL = ROOT / 'templates/agent-team/.agents/skills/elon/SKILL.md'
TRIAGE_BRIEF = ROOT / 'templates/agent-team/docs/agents/triage-worker-brief.md'
FLEET_WATCH_DOC = ROOT / 'docs/agents/fleet-watch.md'
LABELS_DOC = ROOT / 'docs/agents/labels.md'

SPACED_DASH_RE = re.compile(r'(?<=[\w)`]) (?:—|–|-) (?=[\w(`])')
INLINE_CODE_RE = re.compile(r'`[^`\n]*`')
FENCE_RE = re.compile(r'^\s*(```|~~~)')


def make_issue(number, labels=('P1',), title=None, files=('src/a.py',), created='2026-01-01T00:00:00Z'):
    allowed = '\n'.join('- %s' % f for f in files)
    return {
        'number': number,
        'title': title or ('feat(core): issue %d' % number),
        'body': '## Acceptance\n- [ ] done\n\n## Allowed files\n%s\n' % allowed,
        'labels': [{'name': n} for n in ('ready-for-agent', 'size:M') + tuple(labels)],
        'createdAt': created,
    }


def spaced_dash_lines(text):
    hits, in_fence = [], False
    for lineno, line in enumerate(text.splitlines(), 1):
        if FENCE_RE.match(line):
            in_fence = not in_fence
        elif not in_fence and SPACED_DASH_RE.search(INLINE_CODE_RE.sub('', line)):
            hits.append((lineno, line))
    return hits


def _start_rest_stub(ready_dotfiles, ref_issue):
    issues_payload = list(ready_dotfiles)
    ref_re = re.compile(r'^/repos/%s/issues/\d+$' % re.escape(APP_A))

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):  # noqa: A002
            return

        def _send(self, status, body):
            data = json.dumps(body).encode('utf-8')
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):  # noqa: N802
            path = urllib.parse.urlsplit(self.path).path
            if path == '/repos/%s/issues' % DOT:
                self._send(200, issues_payload)
            elif path == '/repos/%s/pulls' % DOT:
                self._send(200, [])
            elif ref_re.match(path):
                self._send(200, ref_issue)
            else:
                self._send(404, {'message': 'Not Found: %s' % path})

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, thread


def run_refuse_before_dotfiles(ready_dotfiles, ref_issue, extra_env=None):
    """Run real worker-startup.sh refuse_before_dotfiles against a local HTTP stub (zero network)."""
    server, thread = _start_rest_stub(ready_dotfiles, ref_issue)
    try:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            (bin_dir / 'orca').write_text(
                '#!/usr/bin/env bash\n'
                'echo \'{"ok":true,"result":{"workers":[],"tasks":[]}}\'\n',
                encoding='utf-8',
            )
            (bin_dir / 'orca').chmod(0o755)
            ref_num = ref_issue.get('number', 10)
            spec_file = root / 'spec.md'
            spec_file.write_text('Refs %s#%d\n\n## Acceptance\n- [ ] ok\n' % (APP_A, ref_num), encoding='utf-8')
            startup_text = STARTUP_PATH.read_text(encoding='utf-8')
            gh_rest_start = startup_text.index('gh_rest() {')
            gh_rest_end = startup_text.index('\n}\n', gh_rest_start) + 3
            liveness_start = startup_text.index("worker_liveness_py='")
            liveness_end = startup_text.index("\n'\n", liveness_start) + 3
            block_start = startup_text.index('drop_blocked_issues() {')
            block_end = startup_text.index('\nrun_label_gate() {', block_start)
            harness = root / 'harness.sh'
            harness.write_text(
                'set -euo pipefail\n'
                'here="%s"\n'
                '. "$here/lib/worker-role.sh"\n'
                'orca=orca\n'
                'python3=python3\n'
                'gh_rest_cli=${GH_REST_CLI:-$here/lib/gh-rest.sh}\n'
                'role_class() { echo builder; }\n'
                'die() { echo "worker-startup: $*" >&2; exit 1; }\n'
                '%s\n%s\n%s\n'
                'refuse_before_dotfiles "%s" "#%d|fullstack-dev" "" "run_x"\n'
                % (
                    str(ROOT / 'script'),
                    startup_text[gh_rest_start:gh_rest_end],
                    startup_text[liveness_start:liveness_end],
                    startup_text[block_start:block_end],
                    str(spec_file),
                    ref_num,
                ),
                encoding='utf-8',
            )
            env = dict(os.environ)
            env.update({
                'PATH': '%s%s%s' % (bin_dir, os.pathsep, env.get('PATH', '')),
                'HOME': str(root),
                'DOTFILES_REPO': DOT,
                'GH_TOKEN': 'test-token',
                'GH_REST_API_BASE': 'http://127.0.0.1:%d' % server.server_address[1],
                'GH_REST_CACHE_DIR': str(root / 'cache'),
                'FLEET_WATCH_STATE': str(root / 'missing-state.json'),
            })
            env.pop('FLEET_WATCH_DOTFILES_LANE', None)
            env.pop('FLEET_WATCH_DOTFILES_DEFERRED', None)
            if extra_env:
                for k, v in extra_env.items():
                    if v is None:
                        env.pop(k, None)
                    else:
                        env[k] = str(v)
            return subprocess.run(['bash', str(harness)], capture_output=True, text=True, env=env, check=False)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)


class StrictPriorityFirstQueue(unittest.TestCase):
    def test_product_p1_beats_dotfiles_p2_and_p3_and_product_p2_beats_dotfiles_p3(self):
        pairs = [
            (DOT, make_issue(1, ('P3',), files=('script/d3.py',))),
            (DOT, make_issue(2, ('P2',), files=('script/d2.py',))),
            (APP_A, make_issue(3, ('P1',), files=('web/a1.ts',))),
            (APP_A, make_issue(4, ('P2',), files=('web/a2.ts',))),
            (DOT, make_issue(5, ('P1',), files=('script/d1.py',))),
            (APP_A, make_issue(6, ('P0',), files=('web/a0.ts',))),
        ]
        pairs.sort(key=lambda pair: fw.issue_scan_queue_key(*pair, repos=[DOT, APP_A]))
        self.assertEqual([p[1]['number'] for p in pairs], [6, 5, 3, 2, 4, 1])

    def test_same_priority_tiebreaker_puts_dotfiles_before_product_repo(self):
        for prio in ('P0', 'P1', 'P2', 'P3'):
            with self.subTest(priority=prio):
                pairs = [
                    (APP_A, make_issue(10, (prio,), files=('web/a.ts',))),
                    (DOT, make_issue(20, (prio,), files=('script/d.py',))),
                ]
                for repos in ([APP_A, DOT], [DOT, APP_A]):
                    ordered = sorted(pairs, key=lambda pair: fw.issue_scan_queue_key(*pair, repos=repos))
                    self.assertEqual([p[1]['number'] for p in ordered], [20, 10])

    def test_dotfiles_p3_never_preempts_product_p1_or_p2_with_or_without_queue_groups(self):
        configs = (
            None,
            {},
            {'work_order': {'queue_groups': [{'name': 'dotfiles', 'repo': DOT}, {'name': 'project-a', 'repo': APP_A}]}},
        )
        for cfg in configs:
            with self.subTest(config=cfg):
                listed = {
                    DOT: [make_issue(1, ('P3',), files=('script/d.py',))],
                    APP_A: [make_issue(2, ('P2',), files=('web/a2.ts',)), make_issue(3, ('P1',), files=('web/a1.ts',))],
                }
                repo, picked = fw.next_ready_issue([DOT, APP_A], listed.get, cfg)
                self.assertEqual((repo, picked['number']), (APP_A, 3))

                listed_p2 = {
                    DOT: [make_issue(1, ('P3',), files=('script/d.py',))],
                    APP_A: [make_issue(2, ('P2',), files=('web/a2.ts',))],
                }
                repo2, picked2 = fw.next_ready_issue([DOT, APP_A], listed_p2.get, cfg)
                self.assertEqual((repo2, picked2['number']), (APP_A, 2))

    def test_multilane_never_lets_dotfiles_p3_preempt_product_p1_or_p2(self):
        cfg = {
            'work_order': {
                'queue_groups': [
                    {'name': 'dotfiles', 'repo': DOT},
                    {'name': 'project-a', 'repo': APP_A},
                    {'name': 'project-b', 'repo': APP_B},
                ]
            }
        }
        candidates = [
            (DOT, make_issue(1, ('P3',), files=('script/d3.py',))),
            (DOT, make_issue(2, ('P2',), files=('script/d2.py',))),
            (APP_A, make_issue(11, ('P1',), files=('web/a1.ts',))),
            (APP_A, make_issue(12, ('P1',), files=('web/a2.ts',))),
            (APP_B, make_issue(21, ('P1',), files=('app/b1.ts',))),
            (APP_A, make_issue(13, ('P2',), files=('web/a3.ts',))),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [DOT, APP_A, APP_B])
        # P1 tier first (interleaved APP_A/APP_B), then P2 tier (DOT before APP_A), then P3 tier (DOT #1 last).
        self.assertEqual([r['number'] for _repo, r in ordered], [11, 21, 12, 2, 13, 1])


class RefuseBeforeDotfilesPriorityGuard(unittest.TestCase):
    def test_higher_priority_product_issue_is_never_blocked_by_lower_priority_dotfiles(self):
        cases = (
            ('dotfiles_P3_allows_product_P1', ('P3',), ('P1',)),
            ('dotfiles_P3_allows_product_P2', ('P3',), ('P2',)),
            ('dotfiles_P3_allows_product_unlabeled_P2', ('P3',), ()),
            ('dotfiles_P2_allows_product_P1', ('P2',), ('P1',)),
            ('dotfiles_unlabeled_P2_allows_product_P1', (), ('P1',)),
        )
        for name, dot_labels, prod_labels in cases:
            with self.subTest(case=name):
                dot_issue = make_issue(2, dot_labels, files=('script/d.py',))
                prod_issue = make_issue(10, prod_labels, files=('web/p.ts',))
                res = run_refuse_before_dotfiles([dot_issue], prod_issue)
                self.assertEqual(res.returncode, 0, '%s unexpectedly refused: %s' % (name, res.stderr))

    def test_same_or_lower_priority_product_issue_is_still_refused_by_dotfiles(self):
        cases = (
            ('dotfiles_P1_refuses_product_P1', ('P1',), ('P1',)),
            ('dotfiles_P1_refuses_product_P2', ('P1',), ('P2',)),
            ('dotfiles_P2_refuses_product_P2', ('P2',), ('P2',)),
            ('dotfiles_P2_refuses_product_P3', ('P2',), ('P3',)),
            ('dotfiles_P3_refuses_product_P3', ('P3',), ('P3',)),
        )
        for name, dot_labels, prod_labels in cases:
            with self.subTest(case=name):
                dot_issue = make_issue(2, dot_labels, files=('script/d.py',))
                prod_issue = make_issue(10, prod_labels, files=('web/p.ts',))
                res = run_refuse_before_dotfiles([dot_issue], prod_issue)
                self.assertNotEqual(res.returncode, 0, '%s should have refused' % name)
                self.assertIn('dotfiles issue #2 is ready and not started', res.stderr)

    def test_refusal_only_names_blocking_tier_dotfiles_issues(self):
        dot_p1 = make_issue(2, ('P1',), files=('script/d1.py',))
        dot_p3 = make_issue(3, ('P3',), files=('script/d3.py',))
        prod_p2 = make_issue(10, ('P2',), files=('web/p.ts',))
        res = run_refuse_before_dotfiles([dot_p1, dot_p3], prod_p2)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('#2', res.stderr)
        self.assertNotIn('#3', res.stderr)

    def test_single_seat_fleet_watch_wave_with_dotfiles_p3_and_product_p1_never_parks_product(self):
        dot_p3 = make_issue(2, ('P3',), files=('script/d3.py',))
        prod_p1 = make_issue(10, ('P1',), files=('web/p1.ts',))
        cfg = {
            'issue_scan': {
                'enabled': True,
                'repos': [DOT, APP_A],
                'repo_roots': {DOT: '/work/dotfiles', APP_A: '/work/project-a'},
                'run': 'run_pf',
                'from_terminal': 'term_coord',
                'host': 'local',
                'agent': 'antigravity',
                'model': 'gemini-helium-high',
                'rework_agent': 'antigravity',
                'rework_model': 'gemini-helium-high',
                'backlog_sweep_interval_seconds': 10 ** 9,
            },
            'local_host': 'local',
            'host_caps': {'local': 1},
            'work_order': {'min_active': 1, 'target_workers': 1, 'max_workers': 1},
        }
        state = {'issue_scan_backlog_sweep_at': NOW}
        started = []

        def start_through_real_guard(cmd):
            started.append(cmd)
            res = run_refuse_before_dotfiles(
                [dot_p3],
                prod_p1,
                extra_env={
                    'FLEET_WATCH': '1',
                    'FLEET_WATCH_DOTFILES_LANE': os.environ.get('FLEET_WATCH_DOTFILES_LANE'),
                    'FLEET_WATCH_DOTFILES_DEFERRED': os.environ.get('FLEET_WATCH_DOTFILES_DEFERRED'),
                },
            )
            return res.returncode

        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            try:
                _notices, bits = fw.issue_scan_pass(
                    cfg, state, NOW, [],
                    list_issues=lambda repo: [dot_p3] if repo == DOT else [prod_p1],
                    pr_fetch=lambda _r: [],
                    list_claimed=lambda _r: [],
                    gate_check=lambda _c: True,
                    admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 1},
                    start_worker=start_through_real_guard,
                )
            finally:
                fw._PASS = None
        self.assertEqual(len(started), 1, bits)
        self.assertIn('issue_start=10', bits)
        self.assertFalse(state.get('parked'), state)


class PolicyAndGuideAlignment(unittest.TestCase):
    def test_job_1d_retired_and_idle_beats_busywork_in_refill_dispatch_and_elon(self):
        refill = REFILL_BRIEF.read_text(encoding='utf-8')
        dispatch = ELON_DISPATCH.read_text(encoding='utf-8')
        elon_agent = ELON_AGENT.read_text(encoding='utf-8')
        elon_skill = ELON_SKILL.read_text(encoding='utf-8')
        for name, text in (
            ('backlog-refill-brief.md', refill),
            ('elon-dispatch.md', dispatch),
            ('elon.md', elon_agent),
            ('elon/SKILL.md', elon_skill),
        ):
            with self.subTest(file=name):
                self.assertNotIn('Job 1d', text)
                self.assertNotIn('passing Review note', text)
                self.assertNotIn('Review: PASS` notes', text)
                self.assertNotIn('harvest confirmed non-blocking defects', text)
                self.assertIn('Idle beats busywork', text)
        for placeholder in ('{supply}', '{target}', '{room}', '{floor}'):
            self.assertIn(placeholder, refill)
        self.assertIn('Refill: nothing left', refill)
        self.assertIn('Jobs 1a, 1b, 1c and 2', refill)

    def test_valid_cause_and_1a_2a_3a_pm_gate_consistent_across_all_five_guides(self):
        guides = (ARCH_PM, ARCH_PM_WORK, TEAM_MD, REFILL_BRIEF, TRIAGE_BRIEF)
        for path in guides:
            text = path.read_text(encoding='utf-8')
            with self.subTest(file=path.name):
                for token in ('Cause:', 'Evidence:', 'accepted-spec', '1A', '2A', '3A',
                              'not planned', 'Elon-approved:', 'Owner-approved:',
                              'issue-label-gate.sh', 'needs-triage'):
                    self.assertIn(token, text)

    def test_fleet_watch_and_labels_docs_state_strict_priority_first_order(self):
        for path in (FLEET_WATCH_DOC, LABELS_DOC):
            doc = path.read_text(encoding='utf-8')
            with self.subTest(file=path.name):
                self.assertIn('P0 > P1 > P2 > P3', doc)
                self.assertIn('same priority', doc)
        labels_doc = LABELS_DOC.read_text(encoding='utf-8')
        self.assertIn('same or lower', labels_doc)

    def test_edited_docs_have_zero_spaced_dash_punctuation(self):
        for path in (ARCH_PM, ARCH_PM_WORK, TEAM_MD, REFILL_BRIEF, ELON_DISPATCH,
                     ELON_AGENT, ELON_SKILL, TRIAGE_BRIEF, FLEET_WATCH_DOC, LABELS_DOC):
            with self.subTest(file=path.name):
                self.assertEqual(spaced_dash_lines(path.read_text(encoding='utf-8')), [])


if __name__ == '__main__':
    unittest.main()
