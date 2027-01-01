#!/usr/bin/env bash
# #2244: each open PR's stage against its size budget. One nudge when a stage first passes its budget, one escalation at
# twice the budget, a digest line per PR over budget, and a rework round restarts Review and Verify but not the Total.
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
import calendar, importlib.util, pathlib, sys, time, unittest
root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location('fleet_watch', root/'fleet-watch.py')
fw = importlib.util.module_from_spec(spec); spec.loader.exec_module(fw)

REPO = 'o/r'
T0 = 1_800_000_000  # builder start
HEAD, HEAD2 = 'a' * 40, 'b' * 40
MIN = 60


def iso(epoch):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(epoch))


def pr(head=HEAD, created=T0 + 5 * MIN, green=None, review=None, verdict=None, checks_fail=False, body='Closes #3'):
    comments = []
    if green is not None:
        comments.append({'body': 'Checks: PASS head=%s' % head, 'createdAt': iso(green)})
    if checks_fail:
        comments.append({'body': 'Checks: FAIL head=%s' % head, 'createdAt': iso(created)})
    if review is not None:
        comments.append({'body': 'Review: PASS head=%s model=gpt-x' % head, 'createdAt': iso(review)})
    if verdict is not None:
        comments.append({'body': 'Verdict: PASS head=%s agent=x model=y' % head, 'createdAt': iso(verdict)})
    return {'number': 7, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head, 'headRefName': 'u/b-3',
            'body': body, 'createdAt': iso(created), 'comments': comments, 'labels': [], 'statusCheckRollup': []}


OWNER = {'dispatchId': 'ctx_b', 'dispatchStatus': 'dispatched', 'terminalState': 'active', 'terminal': 'term_builder',
         'projection': {'outcome': 'in_progress'}, '_task_title': '#3|fullstack-dev'}
STARTED = {'ctx_b': {'started': float(T0), 'title': '#3|fullstack-dev'}}


class Run:
    def __init__(self, size='S', workers=(OWNER,), sent=True, config=None):
        self.size, self.workers, self.sent, self.config = size, list(workers), sent, config
        self.nudges, self.escalations, self.state = [], [], {}

    def nudge(self, handle, text):
        self.nudges.append((handle, text))
        return True

    def escalate(self, text):
        self.escalations.append(text)
        return self.sent

    def __call__(self, row, now, started=STARTED):
        return fw.stage_budget_pass(self.state, now, REPO, [row], self.workers, lambda _r, _p: self.size,
                                    self.nudge, self.escalate, started, config=self.config)


class StageBudget(unittest.TestCase):
    def test_s_pr_past_review_pass_gets_one_nudge_then_one_escalation(self):
        # Review PASS at minute 6, so the Total (20) stays inside budget through minute 18.
        run, review = Run(), T0 + 6 * MIN
        row = pr(green=T0 + 4 * MIN, review=review)
        self.assertEqual(run(row, review + 6 * MIN), [], 'Verify 6 of 6 is inside budget')
        notices = run(row, review + 7 * MIN)
        self.assertEqual(len(run.nudges), 1)
        self.assertEqual(run.nudges[0][0], 'term_builder')
        self.assertIn('Verify budget: 7 of 6 min', run.nudges[0][1])
        self.assertEqual(len(notices), 1)
        self.assertIn('over budget o/r #7 (size S, Verify): Verify 7 of 6 min', notices[0])
        run(row, review + 9 * MIN)
        self.assertEqual((len(run.nudges), run.escalations), (1, []), 'one nudge per stage')
        run(row, review + 12 * MIN)
        self.assertEqual(len(run.escalations), 1)
        self.assertIn('Verify 12 min, twice its 6 min budget (size S): no verifier start', run.escalations[0])
        run(row, review + 14 * MIN)
        verify = [e for e in run.escalations if ' Verify ' in e]
        self.assertEqual(len(verify), 1, 'not a second escalation')

    def test_l_pr_inside_every_budget_gets_nothing(self):
        run = Run('L')
        stages = [
            (pr(), T0 + 20 * MIN),                                                   # Build 20 of 25
            (pr(green=T0 + 22 * MIN), T0 + 26 * MIN),                                # Review 4 of 5
            (pr(green=T0 + 22 * MIN, review=T0 + 26 * MIN), T0 + 35 * MIN),          # Verify 9 of 10
            (pr(green=T0 + 22 * MIN, review=T0 + 26 * MIN, verdict=T0 + 35 * MIN), T0 + 38 * MIN),  # Merge 3, Total 38
        ]
        for row, now in stages:
            self.assertEqual(run(row, now), [], now)
        self.assertEqual((run.nudges, run.escalations), ([], []))

    def test_issue_with_no_size_label_uses_the_m_budget(self):
        self.assertEqual(fw.pr_budget_size(REPO, pr(), lambda _r, _n: ['bug']), 'M')
        self.assertEqual(fw.pr_budget_size(REPO, pr(body='no issue'), lambda _r, _n: ['size:S']), 'M')
        self.assertEqual(fw.pr_budget_size(REPO, pr(body='Closes #3\nCloses #4'),
                                           lambda _r, n: ['size:S'] if n == 3 else ['size:L']), 'L', 'the largest wins')
        self.assertEqual(fw.pr_budget_size(REPO, pr(), lambda _r, _n: None), '', 'unknown is not M')
        run = Run('M')
        self.assertEqual(run(pr(), T0 + 15 * MIN), [], 'Build 15 of 15 under M')
        self.assertIn('Build 16 of 15 min', run(pr(), T0 + 16 * MIN)[0])

    def test_unknown_size_uses_m_and_is_not_cached(self):
        run = Run('')
        self.assertIn('size M?', run(pr(), T0 + 16 * MIN)[0])
        self.assertNotIn('size', run.state['stage_budget'][REPO]['7'])
        run.size = 'S'
        run(pr(), T0 + 17 * MIN)
        self.assertEqual(run.state['stage_budget'][REPO]['7']['size'], 'S')

    def test_rework_round_restarts_review_and_verify_but_not_the_total(self):
        run = Run('M')
        first = pr(green=T0 + 6 * MIN, review=T0 + 8 * MIN)
        run(first, T0 + 9 * MIN)
        # Verdict FAIL, then a new head at minute 12: Review restarts at its first sighting.
        second = pr(head=HEAD2)
        self.assertEqual(run(second, T0 + 12 * MIN), [])
        entry = run.state['stage_budget'][REPO]['7']
        self.assertEqual((entry['round'], entry['start']), (1, T0))
        self.assertEqual(run(second, T0 + 16 * MIN), [], 'Review 4 of 4 from the new head')
        self.assertIn('Review 5 of 4 min', run(second, T0 + 17 * MIN)[0])
        reviewed = pr(head=HEAD2, review=T0 + 18 * MIN)
        self.assertEqual(run(reviewed, T0 + 26 * MIN), [], 'Verify 8 of 8 from the new Review PASS')
        notices = run(reviewed, T0 + 29 * MIN)
        self.assertIn('Total 29 of 28 min', notices[0], 'the Total kept its start')
        self.assertIn('Verify 11 of 8 min', notices[0], 'Verify runs from the new head\'s Review PASS, not minute 8')

    def test_rework_escalation_names_the_round(self):
        run = Run('S')
        run(pr(green=T0 + 3 * MIN, review=T0 + 4 * MIN), T0 + 5 * MIN)
        run(pr(head=HEAD2), T0 + 6 * MIN)
        run(pr(head=HEAD2), T0 + 12 * MIN)
        self.assertTrue(any('Review 6 min' in e and 'rework round 1' in e for e in run.escalations), run.escalations)

    def test_later_worker_for_the_same_issue_does_not_move_the_total_start(self):
        run = Run('L')
        run(pr(), T0 + 10 * MIN)
        later = dict(STARTED, ctx_c={'started': float(T0 + 9 * MIN), 'title': '#3|fullstack-dev'})
        run(pr(), T0 + 40 * MIN, started=later)
        self.assertEqual(run.state['stage_budget'][REPO]['7']['start'], T0)
        no_log = Run('L')
        no_log(pr(), T0 + 10 * MIN, started={})
        self.assertEqual(no_log.state['stage_budget'][REPO]['7']['start'], T0 + 5 * MIN, 'PR createdAt without a log')

    def test_no_live_owner_skips_the_nudge_but_keeps_the_digest_line(self):
        run = Run('S', workers=())
        notices = run(pr(), T0 + 11 * MIN)
        self.assertEqual(run.nudges, [])
        self.assertIn('Build 11 of 10 min', notices[0])
        run.workers = [OWNER]
        run(pr(), T0 + 12 * MIN)
        self.assertEqual(run.nudges, [], 'the stage was already counted as nudged')

    def test_checks_fail_is_named_and_a_failed_send_falls_back_to_urgent(self):
        run = Run('S', sent=False)
        notices = run(pr(checks_fail=True), T0 + 20 * MIN)
        urgent = [n for n in notices if isinstance(n, fw.Urgent)]
        self.assertTrue(urgent and 'Checks FAIL' in urgent[0], notices)

    def test_draft_and_needs_elon_prs_are_skipped_and_closed_prs_dropped(self):
        run = Run('S')
        self.assertEqual(run(dict(pr(), isDraft=True), T0 + 40 * MIN), [])
        self.assertEqual(run(dict(pr(), labels=[{'name': 'needs-elon'}]), T0 + 40 * MIN), [])
        run(pr(), T0 + 40 * MIN)
        self.assertIn('7', run.state['stage_budget'][REPO])
        fw.stage_budget_pass(run.state, T0, REPO, [], [], None, None, None)
        self.assertEqual(run.state['stage_budget'][REPO], {})
        self.assertEqual(fw.stage_budget_pass(run.state, T0, REPO, None, [], None, None, None), [])

    def test_digest_line_replaces_the_older_one(self):
        run, queue = Run('S'), {}
        for minute in (11, 14):
            for notice in run(pr(), T0 + minute * MIN):
                fw.queue_notice(queue, 'run:x', str(notice), isinstance(notice, fw.Urgent), 0, '',
                                getattr(notice, 'key', None))
        lines = [item['text'] for item in queue['run:x'] if 'over budget' in item['text']]
        self.assertEqual(len(lines), 1, queue)
        self.assertIn('Build 14 of 10', lines[0])

    def test_stage_budgets_config_override_tightens_only_and_rejects_invalid(self):
        cfg = {
            'stage_budgets': {
                'S': {'Build': 8, 'Review': 9, 'Verify': 0, 'Merge': True, 'Total': 'bad'},
                'M': {'Review': -3, 'Verify': 6, 'Build': float('nan')},
            },
        }
        s = fw.stage_budget_minutes(cfg, 'S')
        self.assertEqual(s, {'Build': 8, 'Review': 3, 'Verify': 6, 'Merge': 2, 'Total': 20})
        m = fw.stage_budget_minutes(cfg, 'M')
        self.assertEqual(m, {'Build': 15, 'Review': 4, 'Verify': 6, 'Merge': 2, 'Total': 28})
        run = Run('S', config=cfg)
        self.assertEqual(run(pr(), T0 + 8 * MIN), [])
        self.assertIn('Build 9 of 8 min', run(pr(), T0 + 9 * MIN)[0])

    def test_pr_list_fetches_created_at(self):
        self.assertIn('createdAt', fw._PR_LIST_FIELDS.split(','))


if __name__ == '__main__':
    unittest.main(argv=['x'])
PY
