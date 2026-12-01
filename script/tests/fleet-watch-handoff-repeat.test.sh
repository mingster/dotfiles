#!/usr/bin/env bash
# #2242: an unstarted handoff stays open, is listed with its age every pass, and escalates at 15 then every 30 minutes.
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
import importlib.util, pathlib, sys, unittest
root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location('fleet_watch', root/'fleet-watch.py')
fw = importlib.util.module_from_spec(spec); spec.loader.exec_module(fw)

REPO = 'o/r'
FENCED = 'consumer_fenced: worker-start needs the coordinator'
CMD = ['bash', 'worker-startup.sh', '--run', 'run_x', '--from', 'term_fw', '--title', '#7|qa-sdet']
PR = {'number': 7, 'state': 'OPEN', 'headRefName': 'u/b7', 'headRefOid': 'a' * 40, 'body': 'Closes #3'}
VERIFIER = {'dispatchId': 'ctx_v', 'dispatchStatus': 'dispatched', 'terminalState': 'active',
            'projection': {'outcome': 'in_progress'}, '_task_title': 'qa-sdet - verify o/r#7'}


class Run:
    def __init__(self, sent=True, pr=PR):
        self.escalations, self.sent, self.pr = [], sent, pr

    def escalate(self, text):
        self.escalations.append(text)
        return self.sent

    def __call__(self, state, now, workers=(), closed=()):
        return fw.open_handoff_pass(state, now, list(workers), lambda _r, _n: self.pr,
                                    lambda _r: set(closed), self.escalate)


def opened(kind='verifier', number=7, at=0):
    state = {}
    notice = fw.handoff_notice(state, at, kind, REPO, number, FENCED, CMD)
    assert str(notice).startswith('handoff %s %s#%d' % (kind, REPO, number)), notice
    return state


class HandoffRepeat(unittest.TestCase):
    def test_unmatched_verifier_handoff_is_listed_again_with_its_age(self):
        state, run = opened(), Run()
        self.assertEqual(run(state, 0), [], 'the pass that printed the handoff does not list it twice')
        notices = run(state, 5 * 60)
        self.assertEqual(len(notices), 1, notices)
        self.assertIn('handoff verifier o/r#7', notices[0])
        self.assertIn('open 5 min', notices[0])
        self.assertNotIsInstance(notices[0], fw.Urgent)
        self.assertIn('--run run_x', notices[0])
        self.assertEqual(run.escalations, [])

    def test_one_escalation_at_15_minutes_and_the_next_30_minutes_later(self):
        state, run = opened(), Run()
        run(state, 14 * 60)
        self.assertEqual(run.escalations, [])
        run(state, 15 * 60)
        self.assertEqual(len(run.escalations), 1)
        self.assertIn('open 15 min', run.escalations[0])
        for minute in (20, 30, 44):
            run(state, minute * 60)
        self.assertEqual(len(run.escalations), 1, 'no second escalation inside 30 minutes')
        run(state, 45 * 60)
        self.assertEqual(len(run.escalations), 2)

    def test_failed_escalation_send_falls_back_to_an_urgent_line(self):
        state, run = opened(), Run(sent=False)
        notices = run(state, 15 * 60)
        self.assertTrue(any(isinstance(n, fw.Urgent) for n in notices), notices)

    def test_matching_worker_settles_the_handoff(self):
        state, run = opened(), Run()
        self.assertEqual(run(state, 20 * 60, workers=[VERIFIER]), [])
        self.assertNotIn('verifier|o/r#7', state['open_handoffs'])
        self.assertEqual(run(state, 60 * 60), [])
        self.assertEqual(run.escalations, [])

    def test_merged_or_closed_pr_settles_the_handoff(self):
        for pr in (dict(PR, state='MERGED'), dict(PR, state='CLOSED'), False):
            state, run = opened(), Run(pr=pr)
            self.assertEqual(run(state, 20 * 60), [], pr)
            self.assertEqual(state['open_handoffs'], {})

    def test_unknown_pr_state_keeps_the_handoff(self):
        state, run = opened(), Run(pr=None)
        self.assertEqual(len(run(state, 5 * 60)), 1)
        self.assertIn('verifier|o/r#7', state['open_handoffs'])

    def test_issue_handoff_settles_on_a_live_builder_or_a_closed_issue(self):
        builder = dict(VERIFIER, _task_title='#9|fullstack-dev')
        state, run = opened('issue', 9), Run()
        self.assertEqual(len(run(state, 5 * 60)), 1)
        self.assertEqual(run(state, 6 * 60, workers=[builder]), [])
        state = opened('issue', 9)
        self.assertEqual(run(state, 6 * 60, closed={9}), [])

    def test_parked_start_that_is_not_a_handoff_is_not_kept(self):
        state = {}
        fw.handoff_notice(state, 0, 'verifier', REPO, 7, 'some other error', CMD)
        self.assertNotIn('open_handoffs', state)

    def test_relisted_line_replaces_the_older_one_in_the_digest_queue(self):
        state, run = opened(), Run()
        queue = {}
        for minute in (5, 7):
            for notice in run(state, minute * 60):
                fw.queue_notice(queue, 'run:x', str(notice), False, minute * 60, '', notice.key)
        self.assertEqual(len(queue['run:x']), 1, queue)
        self.assertIn('open 7 min', queue['run:x'][0]['text'])

    def test_verdict_for_the_head_settles_a_verifier_handoff(self):
        # A verifier that started and finished between two passes is never seen live; its Verdict settles the handoff.
        state = {}
        fw.handoff_notice(state, 0, 'verifier', REPO, 7, FENCED, CMD, PR['headRefOid'])
        pr = dict(PR, comments=[{'body': 'Verdict: FAIL head=%s agent=x' % PR['headRefOid']}])
        run = Run(pr=pr)
        self.assertEqual(run(state, 60 * 60), [])
        self.assertEqual(state['open_handoffs'], {})
        self.assertEqual(run.escalations, [])

    def test_moved_head_settles_the_old_handoff(self):
        state = {}
        fw.handoff_notice(state, 0, 'rework', REPO, 7, FENCED, CMD, 'b' * 40)
        self.assertEqual(Run()(state, 20 * 60), [], 'the PR head is now aaaa, so the bbbb command is stale')
        self.assertEqual(state['open_handoffs'], {})

    def test_new_head_restarts_the_handoff_clock(self):
        state = {}
        fw.handoff_notice(state, 0, 'verifier', REPO, 7, FENCED, CMD, 'b' * 40)
        fw.handoff_notice(state, 10 * 60, 'verifier', REPO, 7, FENCED, CMD, PR['headRefOid'])
        self.assertEqual(state['open_handoffs']['verifier|o/r#7']['since'], 10 * 60)

    def test_relisted_line_keeps_its_key_through_deliver_notices(self):
        state, run = opened(), Run()
        config = {'runs': [{'id': 'run_x', 'terminal': 'term_fw'}]}
        sent = []
        fw.deliver_notices(config, state, ['first digest line'], lambda *a: sent.append(a), now=0)
        for minute in (5, 7):
            fw.deliver_notices(config, state, run(state, minute * 60), lambda *a: sent.append(a), now=minute * 60)
        items = [item for items in state['notice_queue'].values() for item in items]
        handoff_items = [item for item in items if 'handoff verifier' in item['text']]
        self.assertEqual(len(handoff_items), 1, items)
        self.assertIn('open 7 min', handoff_items[0]['text'])

    def test_escalation_sender_uses_the_escalation_type(self):
        calls = []
        config = {'runs': [{'id': 'run_x', 'terminal': 'term_fw'}]}
        ok = fw.handoff_escalation_sender(config, lambda *a: calls.append(a))('text')
        self.assertTrue(ok)
        self.assertIn('--type', calls[0])
        self.assertEqual(calls[0][calls[0].index('--type') + 1], 'escalation')
        self.assertFalse(fw.handoff_escalation_sender({'runs': []}, lambda *a: calls.append(a))('text'))


if __name__ == '__main__':
    unittest.main(argv=['x'])
PY
