#!/usr/bin/env bash
# #2483: a pass killed during a worker start must not leave the issue skipped as claimed forever.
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
import importlib.util, json, pathlib, sys, unittest
from unittest.mock import patch
root = pathlib.Path(sys.argv[1])
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module
watch = load('fleet_watch', root/'fleet-watch.py')
env = load('fleet_watch_test_env', root/'tests'/'fleet_watch_test_env.py')

REPO = 'owner/app'
NOW = 1_700_000_000.0
CONFIG = {
    'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'run_x', 'from_terminal': 'term_coord',
                   'host': 'local', 'agent': 'cursor', 'model': 'm1', 'repo_roots': {REPO: '/tmp/app'}},
    'host_caps': {'local': 4},
}
ROW = {'number': 8, 'title': 'ticket 8', 'comments': [], 'createdAt': '2026-01-01T00:00:00Z',
       'labels': [{'name': 'ready-for-agent'}],
       'body': ('Refs owner/app#9\n\n## Acceptance\n- [ ] prove it\n\n## Out of scope\nother files\n\n'
                '## Allowed files\n- src/foo.sh\n\nGrill approved: fixture\n\n## Verify\n'
                'bash script/checks-local.sh\n\n## Finish\nSelf-review, run orca worktree set --worktree active '
                '--workspace-status in-review, then worker_done.\n')}

class Killed(BaseException):
    pass

class KilledStart(unittest.TestCase):
    def setUp(self):
        env.guard_gh_writes(self)
        gh = patch.object(watch, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def run_pass(self, state, now, start_worker, persist=lambda: None):
        state['issue_scan_backlog_sweep_at'] = now  # the sweep is never due here (#3401 made it 600s)
        return watch.issue_scan_pass(
            CONFIG, state, now, [], list_issues=lambda _repo: [ROW], pr_fetch=lambda _repo: [],
            gate_check=lambda _cfg: True, admit_fn=lambda *_: {'admitted': True, 'occupied': 0},
            start_worker=start_worker, inventory_ok=True, persist_state=persist,
            start_detached=lambda *_args, **_kwargs: 0)

    def killed_state(self):
        state, disk = {}, []
        def die(_command):
            raise Killed()
        with self.assertRaises(Killed):
            self.run_pass(state, NOW, die, persist=lambda: disk.append(json.dumps(state)))
        saved = json.loads(disk[-1])
        self.assertEqual(saved['issue_scan_pending'], {REPO: [8]})
        return saved

    def next_pass(self, state, now):
        starts = []
        _, log = self.run_pass(state, now, lambda command: starts.append(command) or 0)
        return starts, log

    def test_next_pass_after_the_start_budget_starts_the_issue(self):
        state = self.killed_state()
        starts, log = self.next_pass(state, NOW + 600)
        self.assertEqual(len(starts), 1)
        self.assertIn('issue_pending_drop=8', log)
        self.assertEqual(state['issue_scan_pending'], {REPO: []})

    def test_entry_within_the_start_budget_still_blocks(self):
        state = self.killed_state()
        starts, log = self.next_pass(state, NOW + 599)
        self.assertEqual(starts, [])
        self.assertNotIn('issue_pending_drop=8', log)

    def test_entry_with_no_start_time_ages_from_first_sight(self):
        state = {'issue_scan_pending': {REPO: [8]}}
        self.assertEqual(self.next_pass(state, NOW)[0], [])
        self.assertEqual(len(self.next_pass(state, NOW + 600)[0]), 1)

if __name__ == '__main__':
    unittest.main(argv=['x'])
PY
