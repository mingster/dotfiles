#!/usr/bin/env bash
# #2252: a Review FAIL goes back to the PR's live builder (one mail per head, no new worker). With no live builder the
# FAIL stays a digest line as before (#1209), and a PR labeled needs-redesign is skipped as before.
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
"$PYTHON" - "$(cd "$(dirname "$0")" && pwd)" <<'PY'
import sys, unittest
from unittest.mock import patch
tests = sys.argv[1]
sys.path.insert(0, tests)
import test_fleet_watch_1209 as base  # noqa: E402

fw = base.fw
HEAD = base.HEAD
FAIL = {'body': 'Review: FAIL head=%s\nmissing test for the empty case' % HEAD}


def builder(**extra):
    row = {'terminal': 'term_builder', 'dispatchId': 'ctx_b', 'prNumber': 9, 'role': 'fullstack-dev',
           'workerState': 'running', '_repo': base.REPO}
    row.update(extra)
    return row


def scan(pr, workers, state=None, send_ok=True):
    starts, mails = [], []
    state = {'issue_scan_backlog_sweep_at': 1} if state is None else state
    with patch.object(fw, 'rpc', side_effect=base.fake_rpc):
        notices, bits = fw.issue_scan_pass(
            base.scan_config('/work/app'), state, 1, workers,
            pr_fetch=lambda _r: [pr], list_issues=lambda _r: [],
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=lambda command: starts.append(command) or 0, act=lambda _c: 0,
            notify_worker=lambda terminal, text: mails.append((terminal, text)) or send_ok)
    return starts, mails, notices, bits, state


class FailGoesToBuilder(unittest.TestCase):
    def test_live_builder_gets_the_failure_and_no_worker_starts(self):
        starts, mails, notices, bits, _st = scan(base.open_pr(9, comments=[FAIL]), [builder()])
        self.assertEqual(starts, [])
        self.assertEqual(len(mails), 1)
        self.assertEqual(mails[0][0], 'term_builder')
        self.assertIn('missing test for the empty case', mails[0][1])
        self.assertIn('rework_fail_builder=9', bits)
        self.assertFalse(any(n.startswith('FAIL: send to architect-pm') for n in notices))

    def test_builder_matched_by_branch(self):
        row = builder(branch='feature/x')
        del row['prNumber']
        _s, mails, _n, _b, _st = scan(base.open_pr(9, comments=[FAIL]), [row])
        self.assertEqual(len(mails), 1)

    def test_one_mail_per_head(self):
        pr = base.open_pr(9, comments=[FAIL])
        state = {'issue_scan_backlog_sweep_at': 1}
        counts = [len(scan(pr, [builder()], state)[1]) for _ in range(2)]
        self.assertEqual(counts, [1, 0])

    def test_new_head_mails_again(self):
        state = {'issue_scan_backlog_sweep_at': 1}
        scan(base.open_pr(9, comments=[FAIL]), [builder()], state)
        pr2 = base.open_pr(9, comments=[{'body': 'Review: FAIL head=%s' % ('d' * 40)}])
        pr2['headRefOid'] = 'd' * 40
        self.assertEqual(len(scan(pr2, [builder()], state)[1]), 1)


class FailThatCannotBeSent(unittest.TestCase):
    def test_failed_send_falls_back_to_digest_and_retries_the_mail(self):
        pr = base.open_pr(9, comments=[FAIL])
        state = {'issue_scan_backlog_sweep_at': 1}
        _s, mails, notices, bits, _st = scan(pr, [builder()], state, send_ok=False)
        self.assertEqual(len(mails), 1)
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm') for n in notices))
        self.assertIn('rework_fail_digest=9', bits)
        self.assertEqual(len(scan(pr, [builder()], state)[1]), 1)

    def test_builder_in_another_repo_gets_nothing_and_the_digest_goes_out(self):
        _s, mails, notices, _b, _st = scan(base.open_pr(9, comments=[FAIL]), [builder(_repo='other/repo')])
        self.assertEqual(mails, [])
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm') for n in notices))

    def test_builder_with_unknown_repo_gets_the_digest(self):
        _s, mails, notices, _b, _st = scan(base.open_pr(9, comments=[FAIL]), [builder(_repo='')])
        self.assertEqual(mails, [])
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm') for n in notices))

    def test_builder_without_a_terminal_gets_the_digest(self):
        _s, mails, notices, _b, _st = scan(base.open_pr(9, comments=[FAIL]), [builder(terminal='')])
        self.assertEqual(mails, [])
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm') for n in notices))


class FailWithoutBuilder(unittest.TestCase):
    def check_digest(self, workers):
        starts, mails, notices, bits, _st = scan(base.open_pr(9, comments=[FAIL]), workers)
        self.assertEqual((starts, mails), ([], []))
        self.assertTrue(any(n.startswith('FAIL: send to architect-pm') and '#9' in n for n in notices))
        self.assertIn('rework_fail_digest=9', bits)

    def test_no_worker(self):
        self.check_digest([])

    def test_settled_builder_counts_as_gone(self):
        self.check_digest([builder(workerState='succeeded')])

    def test_released_builder_counts_as_gone(self):
        self.check_digest([builder(released=True)])

    def test_verifier_is_not_the_builder(self):
        self.check_digest([builder(role='qa-sdet')])


class RedesignUnchanged(unittest.TestCase):
    def test_needs_redesign_label_skips_mail_and_digest(self):
        pr = base.open_pr(9, comments=[FAIL])
        pr['labels'] = [{'name': 'needs-redesign'}]
        starts, mails, notices, _b, _st = scan(pr, [builder()])
        self.assertEqual((starts, mails, notices), ([], [], []))


if __name__ == '__main__':
    unittest.main(argv=['x'], verbosity=1)
PY
