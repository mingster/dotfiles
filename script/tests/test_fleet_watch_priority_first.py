"""#3665 (owner policy 2027-01-02): strict P0-P3 priority-first queue order across all repos,
retirement of Job 1d Review-note auto-mining, and Reinforced Option B (1A 2A 3A) PM gate docs."""
import importlib.util
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parents[2]
FW_PATH = ROOT / 'script/fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_priority_first', FW_PATH)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

DOT = 'owner/dotfiles'
APP_A = 'owner/project-a'
APP_B = 'owner/project-b'

ARCH_PM = ROOT / 'templates/agent-team/.claude/agents/architect-pm.md'
ARCH_PM_WORK = ROOT / 'templates/agent-team/docs/agents/architect-pm-work.md'
TEAM_MD = ROOT / 'templates/agent-team/docs/agents/team.md'
REFILL_BRIEF = ROOT / 'templates/agent-team/docs/agents/backlog-refill-brief.md'
ELON_DISPATCH = ROOT / 'templates/agent-team/docs/agents/elon-dispatch.md'
TRIAGE_BRIEF = ROOT / 'templates/agent-team/docs/agents/triage-worker-brief.md'
FLEET_WATCH_DOC = ROOT / 'docs/agents/fleet-watch.md'

SPACED_DASH_RE = re.compile(r'(?<=\w) (?:—|–|-) (?=\w)')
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


class PolicyAndGuideAlignment(unittest.TestCase):
    def test_job_1d_retired_and_idle_beats_busywork_in_refill_and_dispatch(self):
        refill = REFILL_BRIEF.read_text(encoding='utf-8')
        dispatch = ELON_DISPATCH.read_text(encoding='utf-8')
        for name, text in (('backlog-refill-brief.md', refill), ('elon-dispatch.md', dispatch)):
            with self.subTest(file=name):
                self.assertNotIn('Job 1d', text)
                self.assertNotIn('passing Review note', text)
                self.assertNotIn('Review: PASS` notes', text)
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
                self.assertIn('Cause:', text)
                self.assertIn('Evidence:', text)
                self.assertIn('accepted-spec', text)
                self.assertIn('Elon-approved:', text)
                self.assertIn('Owner-approved:', text)
                self.assertIn('issue-label-gate.sh', text)
                self.assertIn('needs-triage', text)

    def test_fleet_watch_doc_states_strict_priority_first_order(self):
        doc = FLEET_WATCH_DOC.read_text(encoding='utf-8')
        self.assertIn('P0 > P1 > P2 > P3', doc)
        self.assertIn('same priority', doc)

    def test_edited_docs_have_zero_spaced_dash_punctuation(self):
        for path in (ARCH_PM, ARCH_PM_WORK, TEAM_MD, REFILL_BRIEF, ELON_DISPATCH, TRIAGE_BRIEF, FLEET_WATCH_DOC):
            with self.subTest(file=path.name):
                self.assertEqual(spaced_dash_lines(path.read_text(encoding='utf-8')), [])


if __name__ == '__main__':
    unittest.main()
