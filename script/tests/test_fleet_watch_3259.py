"""#3259: mixed local/remote waves, dotfiles wave sharing, non-overlapping ready_supply, and refill scheduling."""
import http.server
import importlib.util
import json
import os
import re
import time
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
import urllib.parse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parent.parent.parent
spec = importlib.util.spec_from_file_location('fleet_watch_3259', ROOT / 'script/fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc, live_worker  # noqa: E402
from test_fleet_watch_1216 import row as base_issue_row  # noqa: E402

REPO = 'acme/app'
REPO_B = 'acme/app-b'
DOTFILES = 'acme/dotfiles'
NOW = 1_800_000_000.0
PICK_AGY = {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}}
PICK_CLAUDE = {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}


def make_issue(number, path=None, labels=('ready-for-agent',), extra_body=''):
    out = base_issue_row(number, labels=labels)
    out['body'] = out['body'].replace('src/foo.sh', path or ('src/file_%d.sh' % number))
    if extra_body:
        out['body'] = extra_body + '\n\n' + out['body']
    return out


def fleet_config(
    repos=(REPO,),
    local_host='coord',
    scan_host='local',
    host_caps=None,
    work_order=None,
    repo_roots=None,
    host_load_ceilings=None,
):
    roots = repo_roots or {r: '/work/%s' % r.rsplit('/', 1)[-1] for r in repos}
    cfg = {
        'issue_scan': {
            'enabled': True,
            'repos': list(repos),
            'pr_repos': list(repos),
            'run': 'run_3259',
            'from_terminal': 'term_coord',
            'host': scan_host,
            'agent': 'antigravity',
            'model': 'gemini-helium-high',
            'repo_roots': roots,
        },
        'local_host': local_host,
        'host_caps': dict(host_caps) if host_caps is not None else {
            local_host: 2, 'host-a': 9, 'host-b': 8, 'host-c': 5,
        },
        'work_order': dict(work_order) if work_order is not None else {
            'min_active': 12, 'target_workers': 18, 'max_workers': 18, 'max_starts_per_pass': 10,
        },
    }
    if host_load_ceilings is not None:
        cfg['host_load_ceilings'] = dict(host_load_ceilings)
    return cfg


def _start_gh_rest_stub_server(ready_issues, open_prs=(), ref_issue=None, dotfiles_issues=None):
    """Local HTTP stub for script/lib/gh-rest.sh so refuse_before_dotfiles tests make zero network calls."""
    issues_payload = list(ready_issues)
    prs_payload = list(open_prs)
    ref_payload = ref_issue if ref_issue is not None else {'labels': [{'name': 'ready-for-agent'}], 'title': 'app'}
    dotfiles_issue_map = dict(dotfiles_issues or {})
    ref_issue_re = re.compile(r'^/repos/%s/issues/\d+$' % re.escape(REPO))
    dotfiles_issue_re = re.compile(r'^/repos/%s/issues/(\d+)$' % re.escape(DOTFILES))
    comments_re = re.compile(r'^/repos/%s/issues/(\d+)/comments$' % re.escape(DOTFILES))
    checks_re = re.compile(r'^/repos/%s/commits/([^/]+)/check-runs$' % re.escape(DOTFILES))

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):  # noqa: A002
            return

        def _send_json(self, status, body, etag=None):
            payload = json.dumps(body).encode('utf-8')
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(payload)))
            if etag:
                self.send_header('ETag', etag)
            self.end_headers()
            self.wfile.write(payload)

        def do_GET(self):  # noqa: N802
            path = urllib.parse.urlsplit(self.path).path
            if path == '/repos/%s/issues' % DOTFILES:
                self._send_json(200, issues_payload, etag='"test-issues-etag"')
                return
            if path == '/repos/%s/pulls' % DOTFILES:
                self._send_json(200, prs_payload, etag='"test-pulls-etag"')
                return
            if ref_issue_re.match(path):
                self._send_json(200, ref_payload, etag='"test-ref-etag"')
                return
            m_dot_issue = dotfiles_issue_re.match(path)
            if m_dot_issue:
                num = int(m_dot_issue.group(1))
                if num in dotfiles_issue_map:
                    self._send_json(200, dotfiles_issue_map[num], etag='"test-dot-issue-%d"' % num)
                    return
            m_comments = comments_re.match(path)
            if m_comments:
                num = int(m_comments.group(1))
                rows = []
                for item in prs_payload + issues_payload:
                    if item.get('number') == num and isinstance(item.get('comments'), list):
                        rows = item['comments']
                        break
                self._send_json(200, rows, etag='"test-comments-%d"' % num)
                return
            m_checks = checks_re.match(path)
            if m_checks:
                sha = urllib.parse.unquote(m_checks.group(1))
                runs = []
                for pr in prs_payload:
                    head_sha = (pr.get('head') or {}).get('sha') if isinstance(pr.get('head'), dict) else None
                    if (head_sha or pr.get('headRefOid')) == sha and isinstance(pr.get('statusCheckRollup'), list):
                        runs = pr['statusCheckRollup']
                        break
                self._send_json(200, {'check_runs': runs}, etag='"test-checks-%s"' % sha)
                return
            self._send_json(404, {'message': 'Not Found: %s' % path})

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, thread


def run_refuse_before_dotfiles(ready_issues, open_prs=(), state_data=None, extra_env=None, dotfiles_issues=None, fail_unblocked=False):
    """Run real worker-startup.sh refuse_before_dotfiles against an isolated local REST + ETag cache."""
    startup = ROOT / 'script/worker-startup.sh'
    server, thread = _start_gh_rest_stub_server(ready_issues, open_prs=open_prs, dotfiles_issues=dotfiles_issues)
    try:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            (bin_dir / 'gh').write_text(
                '#!/usr/bin/env bash\n'
                'echo "unexpected gh call in refuse_before_dotfiles test: $*" >&2\n'
                'exit 99\n',
                encoding='utf-8',
            )
            (bin_dir / 'orca').write_text(
                '#!/usr/bin/env bash\n'
                'echo \'{"ok":true,"result":{"workers":[],"tasks":[]}}\'\n',
                encoding='utf-8',
            )
            (bin_dir / 'gh').chmod(0o755)
            (bin_dir / 'orca').chmod(0o755)
            if fail_unblocked:
                (bin_dir / 'python3').write_text(
                    '#!/usr/bin/env bash\n'
                    'case "$*" in\n'
                    '  *dotfiles-unblocked.py*)\n'
                    '    echo "Traceback (most recent call last):" >&2\n'
                    '    echo "  File dotfiles-unblocked.py, line 1" >&2\n'
                    '    echo "RuntimeError: simulated blocker filter crash" >&2\n'
                    '    exit 1\n'
                    '    ;;\n'
                    'esac\n'
                    'exec "%s" "$@"\n' % sys.executable,
                    encoding='utf-8',
                )
                (bin_dir / 'python3').chmod(0o755)
            spec_file = root / 'spec.md'
            spec_file.write_text('Refs acme/app#10\n\n## Acceptance\n- [ ] ok\n', encoding='utf-8')
            startup_text = startup.read_text(encoding='utf-8')
            gh_rest_start = startup_text.index('gh_rest() {')
            gh_rest_end = startup_text.index('\n}\n', gh_rest_start) + 3
            liveness_start = startup_text.index("worker_liveness_py='")
            liveness_end = startup_text.index("\n'\n", liveness_start) + 3
            block_start = startup_text.index('drop_blocked_issues() {')
            block_end = startup_text.index('\nrun_label_gate() {', block_start)
            harness_file = root / 'harness.sh'
            harness_file.write_text(
                'set -euo pipefail\n'
                'here="%s"\n'
                '. "$here/lib/worker-role.sh"\n'
                'orca=orca\n'
                'python3=python3\n'
                'gh_rest_cli=${GH_REST_CLI:-$here/lib/gh-rest.sh}\n'
                'role_class() { echo builder; }\n'
                'die() { echo "worker-startup: $*" >&2; exit 1; }\n'
                '%s\n%s\n%s\n'
                'refuse_before_dotfiles "%s" "#10|fullstack-dev" "" "run_x"\n'
                % (
                    ROOT / 'script',
                    startup_text[gh_rest_start:gh_rest_end],
                    startup_text[liveness_start:liveness_end],
                    startup_text[block_start:block_end],
                    spec_file,
                ),
                encoding='utf-8',
            )
            state_path = root / 'state.json'
            if state_data is not None:
                state_path.write_text(json.dumps(state_data), encoding='utf-8')
            cache_dir = root / 'gh-rest-cache'
            env = {
                **os.environ,
                'PATH': '%s:%s' % (bin_dir, os.environ['PATH']),
                'DOTFILES_REPO': DOTFILES,
                'FLEET_WATCH_STATE': str(state_path),
                'WORKER_STARTUP_LOCK_DIR': str(root / 'locks'),
                'GH_REST_API_BASE': 'http://127.0.0.1:%d' % server.server_address[1],
                'GH_REST_CACHE_DIR': str(cache_dir),
                'GH_TOKEN': 'test-token-3259',
                'NO_PROXY': '127.0.0.1,localhost',
                'no_proxy': '127.0.0.1,localhost',
            }
            for key in (
                'GH_REST_CLI',
                'GITHUB_TOKEN',
                'FLEET_WATCH_MULTILANE',
                'FLEET_WATCH_DOTFILES_ACTIVE',
                'FLEET_WATCH_DOTFILES_LANE',
                'FLEET_WATCH_DOTFILES_DEFERRED',
                'FLEET_WATCH',
            ):
                env.pop(key, None)
            if extra_env:
                env.update(extra_env)
            return subprocess.run(['bash', str(harness_file)], capture_output=True, text=True, env=env, check=False)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)


def flag(command, name):
    return command[command.index(name) + 1]


def run_wave(
    issues_by_repo,
    config=None,
    state=None,
    workers=(),
    admit_fn=None,
    elapsed=100.0,
    start_seconds=95.0,
    reply=None,
    gate_check=None,
    host_loads=None,
    pick_fn=None,
    messages=None,
    list_needs_triage=None,
    list_open=None,
    read_full=None,
    act=None,
    host_maps_repo=None,
    repo_id_lookup=None,
    pr_fetch=None,
    persist_state=None,
    now=NOW,
):
    cfg = config or fleet_config(repos=tuple(issues_by_repo))
    st = {'issue_scan_backlog_sweep_at': now} if state is None else state
    clock = {'t': now}
    lock = threading.Lock()
    rec = {'running': 0, 'peak': 0, 'commands': [], 'envs': [], 'acts': []}
    caps = cfg.get('host_caps') or {}
    local_name = cfg.get('local_host') or 'local'

    def default_admit(host, _c, _w):
        cap = caps.get(host, caps.get(local_name, 4))
        return {'admitted': True, 'occupied': 0, 'cap': cap}

    def start_worker(command):
        with lock:
            begin = clock['t']
            rec['commands'].append(list(command))
            rec['envs'].append({
                'FLEET_WATCH': os.environ.get('FLEET_WATCH'),
                'FLEET_WATCH_DOTFILES_LANE': os.environ.get('FLEET_WATCH_DOTFILES_LANE'),
                'FLEET_WATCH_DOTFILES_DEFERRED': os.environ.get('FLEET_WATCH_DOTFILES_DEFERRED'),
            })
            rec['running'] += 1
            rec['peak'] = max(rec['peak'], rec['running'])
        threading.Event().wait(0.08)
        with lock:
            rec['running'] -= 1
            clock['t'] = max(clock['t'], begin + start_seconds)
        return reply(command) if reply else 0

    def act_cb(cmd):
        rec['acts'].append(list(cmd))
        return act(cmd) if act else 0

    maps_patch = (
        patch.object(fw, '_host_maps_repo', side_effect=host_maps_repo)
        if host_maps_repo is not None
        else patch.object(fw, '_host_maps_repo', return_value=True)
    )
    with patch.object(fw.time, 'time', lambda: clock['t']), \
            patch.object(fw, 'rpc', side_effect=fake_rpc), \
            patch.object(fw, 'run_gh', return_value=0), \
            patch.object(fw, 'brief_lint_missing', return_value=[]), \
            patch.object(fw, 'local_repo_selector', side_effect=lambda root: 'id:local-' + Path(root).name), \
            maps_patch:
        fw.begin_pass_counts()
        fw.begin_pass_clock(now=clock['t'])
        clock['t'] += elapsed
        try:
            notices, bits = fw.issue_scan_pass(
                cfg, st, now, list(workers),
                pr_fetch=pr_fetch or (lambda _r: []),
                list_issues=lambda r: issues_by_repo.get(r),
                gate_check=gate_check or (lambda _c: True),
                admit_fn=admit_fn or default_admit,
                start_worker=start_worker,
                act=act_cb,
                repo_id_lookup=repo_id_lookup or (lambda h, r: 'id-%s-%s' % (h, r.rsplit('/', 1)[-1])),
                pick_fn=pick_fn or (lambda _role, **_kw: PICK_CLAUDE),
                list_backlog=lambda _r: 0,
                host_loads=host_loads,
                messages=messages,
                read_full=read_full,
                list_needs_triage=list_needs_triage,
                list_open=list_open,
                persist_state=persist_state,
            )
        finally:
            fw.end_pass_clock()
            fw._PASS = None
    rec['elapsed'] = clock['t'] - now
    rec['notices'] = [str(n) for n in notices]
    rec['bits'] = bits
    rec['state'] = st
    return rec


class MixedLocalRemoteWave(unittest.TestCase):
    """#3259: healthy coordinator (2 free seats) + remote hosts (9/8/5) overlap 6 starts in one mixed wave."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def _run_wave(self, *args, **kwargs):
        return run_wave(*args, **kwargs)

    def test_healthy_coordinator_and_remote_hosts_overlap_six_starts(self):
        cfg = fleet_config(local_host='coord', host_caps={'coord': 2, 'host-a': 9, 'host-b': 8, 'host-c': 5})
        rec = self._run_wave({REPO: [make_issue(n) for n in range(1, 7)]}, config=cfg, elapsed=100.0, start_seconds=95.0)
        self.assertEqual(len(rec['commands']), 6, rec['bits'])
        self.assertEqual(rec['peak'], 6, 'expected 6 overlapping starts in one mixed wave, got %d' % rec['peak'])
        local_cmds = [c for c in rec['commands'] if '--on' not in c]
        remote_cmds = [c for c in rec['commands'] if '--on' in c]
        self.assertEqual(len(local_cmds), 2, rec['commands'])
        self.assertEqual(len(remote_cmds), 4, rec['commands'])
        for cmd in local_cmds:
            self.assertIn('--local-only', cmd)
            self.assertNotIn('--on', cmd)
        for cmd in remote_cmds:
            self.assertIn('--on', cmd)
            self.assertNotIn('--local-only', cmd)
        self.assertLess(rec['elapsed'], fw.PASS_KILL_LIMIT)

    def test_one_seat_left_on_a_host_is_never_booked_twice_in_a_wave(self):
        cfg = fleet_config(local_host='coord', host_caps={'coord': 2, 'host-a': 9, 'host-b': 8, 'host-c': 5})
        occupied = {'local': 1, 'coord': 1, 'host-a': 8, 'host-b': 0, 'host-c': 0}

        def admit_fn(host, _c, _w):
            cap = cfg['host_caps'].get(host, 2)
            return {'admitted': True, 'occupied': occupied[host], 'cap': cap}

        rec = self._run_wave(
            {REPO: [make_issue(n) for n in range(1, 7)]}, config=cfg, admit_fn=admit_fn,
            elapsed=50.0, start_seconds=45.0,
        )
        self.assertEqual(rec['peak'], 6, rec['bits'])
        hosts = [flag(c, '--on') if '--on' in c else 'local' for c in rec['commands']]
        # Freest remote host wins after local takes its 1 seat: host-b (8 free) takes 4 and host-c (5 free) takes 1 (#3341).
        self.assertEqual(hosts.count('local'), 1, hosts)
        self.assertEqual(hosts.count('host-a'), 0, hosts)
        self.assertEqual(hosts.count('host-b'), 4, hosts)
        self.assertEqual(hosts.count('host-c'), 1, hosts)

    def test_wave_and_pass_caps_stay_bounded(self):
        cfg = fleet_config(work_order={'min_active': 12, 'target_workers': 18, 'max_workers': 18, 'max_starts_per_pass': 8, 'open_pr_ceiling': 0})
        rec = self._run_wave(
            {REPO: [make_issue(n) for n in range(1, 13)]}, config=cfg, elapsed=20.0, start_seconds=40.0,
        )
        self.assertEqual(rec['peak'], fw.ISSUE_START_WAVE)
        self.assertEqual(len(rec['commands']), 8, rec['bits'])
        budget_skips = [b for b in rec['bits'] if b.startswith('issue_start_budget=')]
        self.assertEqual(len(budget_skips), 4, rec['bits'])

    def test_coordinator_over_load_limit_sends_all_starts_to_remote_wave(self):
        cfg = fleet_config(local_host='coord', host_caps={'coord': 2, 'host-a': 2, 'host-b': 2, 'host-c': 2})

        def real_like_admit(host, c, w):
            if host in ('local', 'coord'):
                with patch.dict(os.environ, {'FLEET_WATCH_TEST_LOAD_PER_CORE': '0.75', 'FLEET_WATCH_TEST_FREE_GB': '32'}), \
                        patch.object(fw, 'head_checks_gate_lock', return_value=None):
                    return fw.admit(host, c, w)
            return {'admitted': True, 'occupied': 0, 'cap': cfg['host_caps'][host]}

        rec = self._run_wave(
            {REPO: [make_issue(n) for n in range(1, 7)]}, config=cfg, admit_fn=real_like_admit,
            elapsed=50.0, start_seconds=45.0,
        )
        self.assertEqual(rec['peak'], 6, rec['bits'])
        self.assertEqual(len(rec['commands']), 6, rec['bits'])
        hosts = [flag(c, '--on') for c in rec['commands']]
        self.assertEqual((hosts.count('host-a'), hosts.count('host-b'), hosts.count('host-c')), (2, 2, 2))
        self.assertTrue(all('--local-only' not in c for c in rec['commands']))

    def test_every_host_overloaded_or_full_starts_nothing_and_leaves_issues_unchanged(self):
        cfg = fleet_config(local_host='coord', host_caps={'coord': 2, 'host-a': 9, 'host-b': 8, 'host-c': 5})

        def admit_fn(host, _c, _w):
            if host in ('local', 'coord'):
                return {'admitted': False, 'occupied': 2, 'cap': 2, 'reason': 'coordinator 1m load per core 0.90 >= 0.70'}
            if host == 'host-a':
                return {'admitted': False, 'occupied': 4, 'cap': 9, 'reason': 'load ceiling'}
            return {'admitted': True, 'occupied': cfg['host_caps'][host], 'cap': cfg['host_caps'][host]}

        st = {}
        rec = self._run_wave(
            {REPO: [make_issue(n) for n in range(1, 5)]}, config=cfg, state=st, admit_fn=admit_fn,
        )
        self.assertEqual(rec['commands'], [])
        self.assertEqual(rec['acts'], [])
        self.assertTrue(any(b.startswith('issue_scan_refused=') for b in rec['bits']), rec['bits'])
        self.assertIn('issue_scan_full_host-b', rec['bits'])
        self.assertIn('issue_scan_full_host-c', rec['bits'])
        self.assertIn('backlog_sweep_skip_load', rec['bits'])
        self.assertNotIn('issue_scan_backlog_sweep_at', st)

    def test_conflicting_issues_never_overlap(self):
        cases = [
            ('shared_file', [make_issue(1, 'src/a.sh'), make_issue(2, 'src/a.sh')]),
            ('shared_bundle', [make_issue(1, 'src/a.sh', extra_body='Issues: #99'), make_issue(2, 'src/b.sh', extra_body='Issues: #99')]),
            ('no_files', [dict(make_issue(1, 'src/a.sh'), body='## Acceptance\n- [ ] ok\n'), make_issue(2, 'src/b.sh')]),
        ]
        for name, issues in cases:
            with self.subTest(case=name):
                rec = self._run_wave({REPO: issues}, elapsed=20.0, start_seconds=20.0)
                self.assertEqual(rec['peak'], 1, (name, rec['bits']))

    def test_failed_or_refused_start_frees_seat_and_leaves_deferred_issue_ready(self):
        for label, caps in (('mixed', {'coord': 1, 'host-a': 1}), ('local_only', {'coord': 2})):
            with self.subTest(case=label):
                cfg = fleet_config(
                    local_host='coord',
                    host_caps=caps,
                    work_order={'min_active': 12, 'target_workers': 2, 'max_workers': 2, 'max_starts_per_pass': 10},
                )

                def reply(cmd):
                    if flag(cmd, '--title').startswith('#1|'):
                        return fw.BabysitStartResult(4, 'worker-startup: refused: pull lock busy')
                    return 0

                rec = self._run_wave(
                    {REPO: [make_issue(1), make_issue(2), make_issue(3)]},
                    config=cfg, reply=reply, elapsed=20.0, start_seconds=20.0,
                )
                self.assertEqual(rec['peak'], 2, (label, rec['bits']))
                self.assertIn('issue_start_deferred=1:worker-startup: refused: pull lock busy', rec['bits'])
                self.assertIn('issue_start=2', rec['bits'])
                self.assertIn('issue_start=3', rec['bits'])
                edited_issues = [cmd[3] for cmd in rec['acts'] if cmd[:3] == ['gh', 'issue', 'edit']]
                self.assertNotIn('1', edited_issues, rec['acts'])
                self.assertIn('2', edited_issues, rec['acts'])
                self.assertIn('3', edited_issues, rec['acts'])

    def test_pass_budget_usage_gate_and_single_grok_per_wave(self):
        late = self._run_wave({REPO: [make_issue(n) for n in range(1, 5)]}, elapsed=230.0, start_seconds=45.0)
        self.assertEqual(late['commands'], [])
        self.assertEqual(sum(1 for b in late['bits'] if b.startswith('issue_start_budget=')), 4)
        self.assertLess(late['elapsed'], fw.PASS_KILL_LIMIT)

        gate_answers = iter([True, True, False])
        gated = self._run_wave(
            {REPO: [make_issue(n) for n in range(1, 5)]},
            gate_check=lambda _c: next(gate_answers, False),
            elapsed=20.0, start_seconds=20.0,
        )
        self.assertEqual(len(gated['commands']), 2, gated['bits'])
        self.assertTrue(any(b.startswith('issue_scan_gate=') for b in gated['bits']), gated['bits'])

        grok = self._run_wave({REPO: [make_issue(n) for n in range(1, 7)]}, elapsed=20.0, start_seconds=20.0)
        self.assertEqual(sum(1 for c in grok['commands'] if fw.start_may_take_grok(c)), 1, grok['commands'])


class DotfilesWaveSharing(unittest.TestCase):
    """#3259: dotfiles and another repo share a wave, passing FLEET_WATCH_DOTFILES_LANE=scheduled only when earned."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_dotfiles_and_other_repo_share_wave_with_scheduled_mark(self):
        cfg = fleet_config(repos=(DOTFILES, REPO), local_host='coord', host_caps={'coord': 2, 'host-a': 9})
        rec = run_wave(
            {
                DOTFILES: [make_issue(1, 'docs/a.md')],
                REPO: [make_issue(10, 'src/x.sh'), make_issue(11, 'src/y.sh')],
            },
            config=cfg, elapsed=50.0, start_seconds=45.0,
        )
        self.assertEqual(rec['peak'], 3, rec['bits'])
        self.assertEqual(len(rec['commands']), 3, rec['bits'])
        for env in rec['envs']:
            self.assertEqual(env['FLEET_WATCH'], '1')
            self.assertEqual(env['FLEET_WATCH_DOTFILES_LANE'], 'scheduled')

    def test_scheduled_mark_is_not_passed_without_a_dotfiles_start(self):
        cfg = fleet_config(repos=(DOTFILES, REPO), local_host='coord', host_caps={'coord': 2, 'host-a': 9})
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop('FLEET_WATCH_DOTFILES_LANE', None)
            rec = run_wave(
                {DOTFILES: [], REPO: [make_issue(10, 'src/x.sh'), make_issue(11, 'src/y.sh')]},
                config=cfg, elapsed=50.0, start_seconds=45.0,
            )
        self.assertEqual(len(rec['commands']), 2)
        for env in rec['envs']:
            self.assertIsNone(env['FLEET_WATCH_DOTFILES_LANE'])

    def test_scheduled_mark_carries_to_later_wave_only_if_dotfiles_started(self):
        cfg = fleet_config(
            repos=(DOTFILES, REPO),
            local_host='coord',
            host_caps={'coord': 2, 'host-a': 9},
            work_order={'min_active': 12, 'target_workers': 18, 'max_workers': 18, 'max_starts_per_pass': 10},
        )
        issues_app = [make_issue(10 + i, 'src/f%d.sh' % i) for i in range(6)]
        rec_fail = run_wave(
            {DOTFILES: [make_issue(1, 'docs/a.md')], REPO: issues_app},
            config=cfg, elapsed=10.0, start_seconds=10.0,
            reply=lambda cmd: fw.BabysitStartResult(4, 'deferred') if flag(cmd, '--title').startswith('#1|') else 0,
        )
        self.assertEqual(len(rec_fail['envs']), 7)
        self.assertEqual(rec_fail['envs'][0]['FLEET_WATCH_DOTFILES_LANE'], 'scheduled')
        self.assertIsNone(rec_fail['envs'][-1]['FLEET_WATCH_DOTFILES_LANE'])

        rec_ok = run_wave(
            {DOTFILES: [make_issue(1, 'docs/a.md')], REPO: issues_app},
            config=cfg, elapsed=10.0, start_seconds=10.0,
        )
        self.assertEqual(len(rec_ok['envs']), 7)
        self.assertEqual(rec_ok['envs'][-1]['FLEET_WATCH_DOTFILES_LANE'], 'scheduled')

    def test_worker_startup_allows_other_repo_when_scheduled_mark_set(self):
        """Real worker-startup.sh refuse_before_dotfiles allows the other repo with FLEET_WATCH_DOTFILES_LANE=scheduled and refuses without it."""
        ready_one = [{'number': 1, 'labels': [{'name': 'ready-for-agent'}], 'title': 'dot', 'body': '## Acceptance\n- x', 'comments': []}]
        refused = run_refuse_before_dotfiles(ready_one)
        self.assertNotEqual(refused.returncode, 0, refused.stderr)
        self.assertIn('dotfiles issue #1 is ready and not started', refused.stderr)

        allowed = run_refuse_before_dotfiles(
            ready_one,
            extra_env={'FLEET_WATCH': '1', 'FLEET_WATCH_DOTFILES_LANE': 'scheduled'},
        )
        self.assertEqual(allowed.returncode, 0, allowed.stderr)
        self.assertIn('multi-lane: allowing acme/app#10', allowed.stderr)

    def test_drop_blocked_issues_filters_payload_larger_than_1_5_mb(self):
        """#3578: drop_blocked_issues filters >1.5 MB REST issue payloads via stdin and drops blocked issues."""
        pad = 'x' * 45_000
        all_blocked = [
            {
                'number': 1 + i,
                'labels': [{'name': 'ready-for-agent'}],
                'title': 'dot %d' % (1 + i),
                'body': 'Blocked by #9000\n\n## Acceptance\n- [ ] ok\n' + pad,
                'comments': 0,
            }
            for i in range(36)
        ]
        self.assertGreater(len(json.dumps(all_blocked).encode('utf-8')), 1_500_000)

        allowed = run_refuse_before_dotfiles(
            all_blocked,
            dotfiles_issues={9000: {'state': 'open'}},
        )
        self.assertEqual(allowed.returncode, 0, allowed.stderr)
        self.assertEqual(allowed.stderr.strip(), '')

        mixed = list(all_blocked)
        mixed[1] = {
            'number': 2,
            'labels': [{'name': 'ready-for-agent'}],
            'title': 'dot 2',
            'body': 'Blocked by #9001\n\n## Acceptance\n- [ ] ok\n' + pad,
            'comments': 0,
        }
        refused = run_refuse_before_dotfiles(
            mixed,
            dotfiles_issues={9000: {'state': 'open'}, 9001: {'state': 'closed'}},
        )
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn('dotfiles issue #2 is ready and not started', refused.stderr)
        self.assertNotIn('#1', refused.stderr)

    def test_drop_blocked_issues_failure_logs_one_stderr_line_and_continues(self):
        """#3578 negative path: when drop_blocked_issues fails, one line on stderr says so and the start goes on."""
        ready_one = [
            {
                'number': 1,
                'labels': [{'name': 'ready-for-agent'}],
                'title': 'dot',
                'body': 'Blocked by #9000\n\n## Acceptance\n- [ ] ok',
                'comments': 0,
            }
        ]
        allowed = run_refuse_before_dotfiles(
            ready_one,
            dotfiles_issues={9000: {'state': 'open'}},
            extra_env={'FLEET_WATCH': '1', 'FLEET_WATCH_DOTFILES_LANE': 'scheduled'},
            fail_unblocked=True,
        )
        self.assertEqual(allowed.returncode, 0, allowed.stderr)
        warn_lines = [line for line in allowed.stderr.splitlines() if 'drop_blocked_issues' in line]
        self.assertEqual(len(warn_lines), 1, allowed.stderr)
        self.assertNotIn('Traceback', allowed.stderr)
        self.assertEqual(len(allowed.stderr.splitlines()), 2, allowed.stderr)
        self.assertIn('simulated blocker filter crash', warn_lines[0])
        self.assertIn('multi-lane: allowing acme/app#10', allowed.stderr)

        refused = run_refuse_before_dotfiles(
            ready_one,
            dotfiles_issues={9000: {'state': 'open'}},
            fail_unblocked=True,
        )
        self.assertNotEqual(refused.returncode, 0)
        refused_warn = [line for line in refused.stderr.splitlines() if 'drop_blocked_issues' in line]
        self.assertEqual(len(refused_warn), 1, refused.stderr)
        self.assertNotIn('Traceback', refused.stderr)
        self.assertEqual(len(refused.stderr.splitlines()), 2, refused.stderr)
        self.assertIn('dotfiles issue #1 is ready and not started', refused.stderr)


class RefillSchedulingHostSupplyAndStop(unittest.TestCase):
    """#3259: refill wave sharing, hardware-aware host selection, non-overlapping supply, and nothing-left stop/re-arm."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_refill_shares_first_wave_with_issue_starts_on_running_pass_clock(self):
        cfg = fleet_config(local_host='coord', host_caps={'coord': 2, 'host-a': 9, 'host-b': 8, 'host-c': 5})
        rec = run_wave(
            {REPO: [make_issue(n) for n in range(1, 11)]},
            config=cfg, state={}, elapsed=100.0, start_seconds=95.0,
        )
        self.assertEqual(rec['peak'], 6, rec['bits'])
        self.assertIn('backlog_sweep_start=architect-pm', rec['bits'])
        self.assertNotIn('backlog_sweep_budget=%s' % REPO, rec['bits'])
        refills = [c for c in rec['commands'] if flag(c, '--name') == 'backlog-architect-pm']
        self.assertEqual(len(refills), 1)
        for cmd in rec['commands']:
            self.assertTrue(('--local-only' in cmd) ^ ('--on' in cmd), cmd)

    def test_refill_avoids_coordinator_over_load_hardware_or_cap_and_picks_remote(self):
        cases = [
            (
                'load_limit',
                lambda h, _c, _w: {'admitted': h not in ('local', 'coord'), 'occupied': 0, 'cap': 2, 'reason': 'coordinator 1m load per core 0.80 >= 0.70'},
                None,
            ),
            (
                'hardware_limit',
                lambda h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 2},
                {'coord': (8.0, 8, 8.0, 32.0), 'host-a': (1.0, 14, 1.0, 32.0)},
            ),
            (
                'host_cap',
                lambda h, _c, _w: {'admitted': True, 'occupied': 2 if h in ('local', 'coord') else 0, 'cap': 2},
                None,
            ),
        ]
        for label, admit_fn, loads in cases:
            with self.subTest(case=label):
                cfg = fleet_config(
                    local_host='coord',
                    host_caps={'coord': 2, 'host-a': 9, 'host-b': 8, 'host-c': 5},
                    host_load_ceilings={'coord': 8, 'host-a': 14} if loads else None,
                )
                rec = run_wave(
                    {REPO: []}, config=cfg, state={}, admit_fn=admit_fn, host_loads=loads,
                    elapsed=20.0, start_seconds=10.0,
                )
                refills = [c for c in rec['commands'] if flag(c, '--name') == 'backlog-architect-pm']
                self.assertEqual(len(refills), 1, (label, rec['bits']))
                self.assertEqual(flag(refills[0], '--on'), 'host-a', (label, refills[0]))

    def test_ready_supply_counts_only_non_overlapping_issues(self):
        shared = [(REPO, make_issue(n, 'src/shared.sh')) for n in range(1, 13)]
        self.assertEqual(fw.ready_supply(shared, lambda _r, _i: False), 1)
        bundled = [(REPO, make_issue(n, 'src/f%d.sh' % n, extra_body='Issues: #999')) for n in range(1, 13)]
        self.assertEqual(fw.ready_supply(bundled, lambda _r, _i: False), 1)
        no_files = [(REPO, dict(make_issue(n), body='## Acceptance\n- [ ] ok\n')) for n in range(1, 13)]
        self.assertEqual(fw.ready_supply(no_files, lambda _r, _i: False), 1)
        mixed = [(REPO, dict(make_issue(1), body='## Acceptance\n- [ ] ok\n'))] + [
            (REPO, make_issue(n, 'src/f%d.sh' % n)) for n in range(2, 14)
        ]
        self.assertEqual(fw.ready_supply(mixed, lambda _r, _i: False), 12)
        cross = [(REPO, make_issue(n, 'src/f%d.sh' % n)) for n in range(1, 7)] + [
            (DOTFILES, make_issue(n, 'src/f%d.sh' % n)) for n in range(1, 7)
        ]
        self.assertEqual(fw.ready_supply(cross, lambda _r, _i: False), 12)

        rec = run_wave(
            {REPO: [make_issue(n, 'src/shared.sh') for n in range(1, 13)]},
            state={}, elapsed=20.0, start_seconds=10.0,
        )
        self.assertIn('backlog_floor_low=1', rec['bits'])
        self.assertIn('backlog_sweep_start=architect-pm', rec['bits'])

    def test_refill_stops_only_on_clear_nothing_left_and_rearms_on_new_or_changed_issue_or_spec(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'app'
            spec_dir = root / 'docs' / 'intent' / 'feat-a'
            spec_dir.mkdir(parents=True)
            spec_file = spec_dir / 'spec.md'
            spec_file.write_text('Status: Proposed\n', encoding='utf-8')
            cfg = fleet_config(repos=(REPO,), repo_roots={REPO: str(root)})
            triage_rows = {'50': {'updated_at': '2026-12-30T00:00:00Z', 'labels': ['needs-triage']}}
            st = {}

            rec1 = run_wave(
                {REPO: []}, config=cfg, state=st, now=NOW,
                reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_refill_1'),
                list_needs_triage=lambda _r: dict(triage_rows),
            )
            self.assertIn('backlog_sweep_start=architect-pm', rec1['bits'])
            self.assertEqual(st['issue_scan_backlog_sweep_run']['dispatch_id'], 'ctx_refill_1')

            # First succeeded nothing-left report adds count=1 without backoff or HIGH alert; refill #2 starts when timer is due.
            done_msg_1 = {
                'id': 'm1', 'type': 'worker_done',
                'body': 'Promoted: none\nFiled: none\nRefill: nothing left\n',
                'payload': {'dispatchId': 'ctx_refill_1', 'outcome': 'succeeded'},
            }
            rec2 = run_wave(
                {REPO: []}, config=cfg, state=st, now=NOW + 200,
                workers=[], messages=[done_msg_1],
                reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_refill_2'),
                list_needs_triage=lambda _r: dict(triage_rows),
            )
            self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 1)
            self.assertFalse(any(n.startswith('HIGH refill-nothing-left:') for n in rec2['notices']), rec2['notices'])
            self.assertIn('backlog_sweep_start=architect-pm', rec2['bits'])

            # Second succeeded nothing-left (via read_full + remote rejected copy) hits count=2 -> 1h backoff + immediate HIGH notice.
            remote_rejected = {
                'id': 'm2', 'type': 'worker_done',
                'body': 'Orca rejected this worker_done: worker_done references unknown dispatch\n\nOriginal body:\nChecking...' + fw._TRUNCATED_SUFFIX,
                'payload': {'dispatchId': 'ctx_refill_2'},
            }
            remote_worker = {
                'dispatchId': 'ctx_refill_2', 'state': 'succeeded', 'terminalState': 'released',
                '_task_title': '#0|architect-pm',
            }
            rec3 = run_wave(
                {REPO: []}, config=cfg, state=st, now=NOW + 400,
                workers=[remote_worker], messages=[remote_rejected],
                read_full=lambda: {'m2': 'Orca rejected this worker_done\n\nOriginal body:\nNo unblocked needs-triage issues left. No accepted spec without tickets.'},
                list_needs_triage=lambda _r: dict(triage_rows),
            )
            self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2)
            self.assertIn('backlog_sweep_skip_backoff', rec3['bits'])
            self.assertEqual(rec3['commands'], [])
            self.assertTrue(any(n.startswith('HIGH refill-nothing-left:') for n in rec3['notices']), rec3['notices'])

            # Editing timestamp/labels on already-open issue #50 does NOT clear count or backoff (#3489).
            triage_rows['50'] = {'updated_at': '2026-12-30T02:00:00Z', 'labels': ['owner']}
            rec4 = run_wave(
                {REPO: []}, config=cfg, state=st, now=NOW + 1200,
                list_needs_triage=lambda _r: dict(triage_rows),
            )
            self.assertIn('backlog_sweep_skip_backoff', rec4['bits'])
            self.assertEqual(rec4['commands'], [])
            self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2)

            # Spec changes from Proposed to Accepted -> clears count and wait; normal timer already elapsed so refill starts.
            spec_file.write_text('Status: Accepted\n', encoding='utf-8')
            rec5 = run_wave(
                {REPO: []}, config=cfg, state=st, now=NOW + 1500,
                reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_refill_3'),
                list_needs_triage=lambda _r: dict(triage_rows),
            )
            self.assertNotIn('issue_scan_backlog_sweep_exhausted', st)
            self.assertIn('backlog_sweep_start=architect-pm', rec5['bits'])

    def test_two_repo_refill_exhaustion_is_tracked_per_repo(self):
        """Two consecutive nothing-left reports from repo B back off only repo B; repo A still refills normally."""
        with tempfile.TemporaryDirectory() as tmp:
            root_a = Path(tmp) / 'app-a'
            root_b = Path(tmp) / 'app-b'
            root_a.mkdir()
            root_b.mkdir()
            cfg = fleet_config(
                repos=(REPO, REPO_B),
                local_host='coord',
                host_caps={'coord': 2, 'host-a': 4},
                repo_roots={REPO: str(root_a), REPO_B: str(root_b)},
            )
            triage = {
                REPO: {'10': {'updated_at': '2026-12-30T00:00:00Z', 'labels': ['needs-triage']}},
                REPO_B: {},
            }
            st = {}

            # Pass 1: coordinator overloaded, host-a only maps REPO_B -> refill #1 starts in REPO_B.
            rec1 = run_wave(
                {REPO: [], REPO_B: []}, config=cfg, state=st, now=NOW,
                admit_fn=lambda h, _c, _w: {'admitted': h == 'host-a', 'occupied': 0, 'cap': 4, 'reason': 'load'},
                host_maps_repo=lambda _c, h, r: h == 'host-a' and r == REPO_B,
                reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_b1'),
                list_needs_triage=lambda r: dict(triage[r]),
            )
            self.assertIn('backlog_sweep_start=architect-pm', rec1['bits'])
            self.assertEqual(st['issue_scan_backlog_sweep_run']['repo'], REPO_B)

            # Pass 2: REPO_B reports nothing left #1 -> count=1; host-a starts REPO_B refill #2 after 120s.
            done_b1 = {
                'id': 'mb1', 'type': 'worker_done', 'body': 'Refill: nothing left',
                'payload': {'dispatchId': 'ctx_b1', 'outcome': 'succeeded'},
            }
            rec2 = run_wave(
                {REPO: [], REPO_B: []}, config=cfg, state=st, now=NOW + 180,
                admit_fn=lambda h, _c, _w: {'admitted': h == 'host-a', 'occupied': 0, 'cap': 4, 'reason': 'load'},
                host_maps_repo=lambda _c, h, r: h == 'host-a' and r == REPO_B,
                messages=[done_b1],
                reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_b2'),
                list_needs_triage=lambda r: dict(triage[r]),
            )
            self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO_B]['count'], 1)
            self.assertIn('backlog_sweep_start=architect-pm', rec2['bits'])
            self.assertEqual(st['issue_scan_backlog_sweep_run']['repo'], REPO_B)

            # Pass 3: REPO_B reports nothing left #2 -> REPO_B enters 1h backoff; coordinator is free -> REPO_A starts!
            done_b2 = {
                'id': 'mb2', 'type': 'worker_done', 'body': 'Refill: nothing left',
                'payload': {'dispatchId': 'ctx_b2', 'outcome': 'succeeded'},
            }
            rec3 = run_wave(
                {REPO: [], REPO_B: []}, config=cfg, state=st, now=NOW + 360,
                messages=[done_b2],
                reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_a1'),
                list_needs_triage=lambda r: dict(triage[r]),
            )
            self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO_B]['count'], 2)
            self.assertNotIn(REPO, st['issue_scan_backlog_sweep_exhausted'])
            self.assertIn('backlog_sweep_start=architect-pm', rec3['bits'])
            self.assertEqual(st['issue_scan_backlog_sweep_run']['repo'], REPO)

            # Pass 4 & 5: REPO_A also reports nothing left twice -> now both repos are in 1h backoff.
            done_a1 = {
                'id': 'ma1', 'type': 'worker_done', 'body': 'Refill: nothing left',
                'payload': {'dispatchId': 'ctx_a1', 'outcome': 'succeeded'},
            }
            rec4 = run_wave(
                {REPO: [], REPO_B: []}, config=cfg, state=st, now=NOW + 540,
                messages=[done_a1],
                reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_a2'),
                list_needs_triage=lambda r: dict(triage[r]),
            )
            self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 1)
            self.assertIn('backlog_sweep_start=architect-pm', rec4['bits'])
            self.assertEqual(st['issue_scan_backlog_sweep_run']['repo'], REPO)

            done_a2 = {
                'id': 'ma2', 'type': 'worker_done', 'body': 'Refill: nothing left',
                'payload': {'dispatchId': 'ctx_a2', 'outcome': 'succeeded'},
            }
            rec5 = run_wave(
                {REPO: [], REPO_B: []}, config=cfg, state=st, now=NOW + 720,
                messages=[done_a2],
                list_needs_triage=lambda r: dict(triage[r]),
            )
            self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2)
            self.assertIn('backlog_sweep_skip_backoff', rec5['bits'])
            self.assertEqual(rec5['commands'], [])

            # Pass 6: new issue in REPO_B clears only REPO_B's backoff and starts REPO_B (normal timer elapsed).
            triage[REPO_B]['99'] = {'updated_at': '2026-12-30T03:00:00Z', 'labels': ['needs-triage']}
            rec6 = run_wave(
                {REPO: [], REPO_B: []}, config=cfg, state=st, now=NOW + 900,
                reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_b3'),
                list_needs_triage=lambda r: dict(triage[r]),
            )
            self.assertNotIn(REPO_B, st.get('issue_scan_backlog_sweep_exhausted') or {})
            self.assertIn(REPO, st.get('issue_scan_backlog_sweep_exhausted') or {})
            self.assertIn('backlog_sweep_start=architect-pm', rec6['bits'])
            self.assertEqual(st['issue_scan_backlog_sweep_run']['repo'], REPO_B)

    def test_failed_stopped_or_unclear_refill_never_counts_as_nothing_left(self):
        cases = [
            ('failed', 'failed', 'Refill: nothing left'),
            ('stopped', 'stopped', 'Refill: nothing left'),
            ('unclear', 'succeeded', 'Finished looking through issues.'),
            ('partial_only_specs', 'succeeded', 'No accepted spec has an unfiled ticket.'),
            ('partial_only_triage', 'succeeded', 'No unblocked needs-triage issues left.'),
            ('truncated_unread', 'succeeded', 'Checking backlog... ' + fw._TRUNCATED_SUFFIX),
        ]
        for label, outcome, body in cases:
            with self.subTest(case=label):
                st = {}
                rec1 = run_wave(
                    {REPO: []}, state=st, now=NOW,
                    reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_r'),
                    list_needs_triage=lambda _r: {},
                )
                self.assertIn('backlog_sweep_start=architect-pm', rec1['bits'])
                worker = {'dispatchId': 'ctx_r', 'state': outcome, 'terminalState': 'released', '_task_title': '#0|architect-pm'}
                msg = {'id': 'm1', 'type': 'worker_done', 'body': body, 'payload': {'dispatchId': 'ctx_r', 'outcome': outcome}}
                rec2 = run_wave(
                    {REPO: []}, state=st, now=NOW + 119, workers=[worker], messages=[msg],
                    list_needs_triage=lambda _r: {},
                )
                self.assertNotIn('issue_scan_backlog_sweep_exhausted', st, label)
                self.assertIn('backlog_sweep_skip_recent', rec2['bits'], label)
                rec3 = run_wave(
                    {REPO: []}, state=st, now=NOW + 120, workers=[], messages=[],
                    list_needs_triage=lambda _r: {},
                )
                self.assertIn('backlog_sweep_start=architect-pm', rec3['bits'], label)

    def test_between_floor_and_target_refill_does_not_steal_wave_one_seat(self):
        cfg = fleet_config(
            local_host='coord',
            host_caps={'coord': 2, 'host-a': 4},
            work_order={'min_active': 12, 'target_workers': 18, 'max_workers': 18, 'max_starts_per_pass': 10},
        )
        rec = run_wave(
            {REPO: [make_issue(n) for n in range(1, 13)]},
            config=cfg, state={}, elapsed=20.0, start_seconds=10.0,
        )
        self.assertEqual(len(rec['commands']), 6, rec['bits'])
        self.assertEqual([c for c in rec['commands'] if flag(c, '--name') == 'backlog-architect-pm'], [])
        self.assertIn('backlog_sweep_skip_load', rec['bits'])

    def test_refill_negative_paths_unreadable_live_and_caps(self):
        st = {}
        rec_unreadable = run_wave({REPO: None}, state=st, now=NOW)
        self.assertEqual(rec_unreadable['commands'], [])
        self.assertIn('backlog_sweep_list_failed', rec_unreadable['bits'])
        self.assertNotIn('issue_scan_backlog_sweep_at', st)

        live_refill = live_worker('#0|architect-pm')
        rec_live = run_wave({REPO: []}, state={}, workers=[live_refill], now=NOW)
        self.assertEqual(rec_live['commands'], [])
        self.assertIn('backlog_sweep_skip_live', rec_live['bits'])

        cfg = fleet_config(work_order={'min_active': 1, 'target_workers': 2, 'max_workers': 2, 'max_starts_per_pass': 10})
        rec_cap = run_wave(
            {REPO: [make_issue(1), make_issue(2)]}, config=cfg, state={}, now=NOW,
            elapsed=20.0, start_seconds=10.0,
        )
        self.assertEqual(len(rec_cap['commands']), 2)
        self.assertEqual([c for c in rec_cap['commands'] if flag(c, '--name') == 'backlog-architect-pm'], [])


class DotfilesFirstExemptionCompleteness(unittest.TestCase):
    """#3281: dotfiles-first exemptions on open-PR, fix-round, and pass-budget skips plus cross-host visibility."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def _run_refuse_before_dotfiles(self, ready_issues, open_prs=(), state_data=None, extra_env=None):
        return run_refuse_before_dotfiles(ready_issues, open_prs=open_prs, state_data=state_data, extra_env=extra_env)

    def test_open_pr_skip_writes_exemption_and_unblocks_other_repo(self):
        cfg = fleet_config(repos=(DOTFILES, REPO), local_host='coord', host_caps={'coord': 2, 'host-a': 4})
        real_now = time.time()
        st = {'issue_scan_backlog_sweep_at': real_now}
        persisted = []
        open_pr = {
            'number': 101, 'state': 'OPEN', 'isDraft': False,
            'headRefName': 'issue-1', 'headRefOid': 'abc1234', 'body': 'Closes #1\n',
        }
        rec = run_wave(
            {DOTFILES: [make_issue(1, 'docs/a.md')], REPO: [make_issue(10, 'src/x.sh')]},
            config=cfg, state=st, now=real_now, elapsed=20.0, start_seconds=20.0,
            pr_fetch=lambda r: [open_pr] if r == DOTFILES else [],
            persist_state=lambda: persisted.append(dict(st.get('dotfiles_deferred') or {})),
        )
        self.assertIn('issue_open_pr=1', rec['bits'])
        self.assertIn('issue_start=10', rec['bits'])
        self.assertEqual(st.get('dotfiles_deferred'), {'1': real_now})
        self.assertTrue(any(snap.get('1') == real_now for snap in persisted), persisted)
        self.assertEqual(len(rec['envs']), 1)
        self.assertIsNone(rec['envs'][0]['FLEET_WATCH_DOTFILES_LANE'])
        self.assertEqual(rec['envs'][0]['FLEET_WATCH_DOTFILES_DEFERRED'], '1')

        ready_dot = [{'number': 1, 'labels': [{'name': 'ready-for-agent'}], 'title': 'dot', 'body': '## Acceptance\n- x', 'comments': []}]
        allowed = self._run_refuse_before_dotfiles(ready_dot, open_prs=[], state_data=st)
        self.assertEqual(allowed.returncode, 0, allowed.stderr)

    def test_active_fix_round_skip_writes_exemption(self):
        cfg = fleet_config(repos=(DOTFILES, REPO), local_host='coord', host_caps={'coord': 2, 'host-a': 4})
        fix_issue = make_issue(2, 'docs/b.md', extra_body='## Fix round\n- Fix review finding')
        head_sha = 'a' * 40
        failed_review_pr = {
            'number': 102, 'state': 'OPEN', 'isDraft': False,
            'headRefName': 'issue-2', 'headRefOid': head_sha,
            'body': 'Closes #2\n',
            'labels': [],
            'statusCheckRollup': [{'name': 'Review', 'status': 'COMPLETED', 'conclusion': 'FAILURE'}],
            'comments': [{'body': 'Review: FAIL\nHead: %s\nClass: mechanical\n' % head_sha}],
        }
        cases = (
            ('fix_round_live', dict(failed_review_pr), [live_worker('#102|fullstack-dev')], {}, 'issue_fix_round_live=2'),
            ('fix_round_held', dict(failed_review_pr, labels=[{'name': 'needs-elon'}]), [], {}, 'issue_fix_round_held=2'),
            ('fix_round_seen', dict(failed_review_pr), [], {'issue_scan_rework': {DOTFILES: {head_sha: True}}}, 'issue_fix_round_seen=2'),
            ('fix_round_cap', dict(failed_review_pr), [], {'issue_scan_rework_rounds': {DOTFILES: {'102': 2}}}, 'issue_fix_round_cap=2'),
        )
        for label, pr_row, workers, extra_state, expected_bit in cases:
            with self.subTest(case=label):
                st = {'issue_scan_backlog_sweep_at': NOW, **extra_state}
                rec = run_wave(
                    {DOTFILES: [fix_issue], REPO: [make_issue(10, 'src/x.sh')]},
                    config=cfg, state=st, workers=workers, now=NOW, elapsed=20.0, start_seconds=20.0,
                    pr_fetch=lambda r, row=pr_row: [row] if r == DOTFILES else [],
                )
                self.assertIn(expected_bit, rec['bits'], label)
                self.assertIn('issue_start=10', rec['bits'], label)
                self.assertEqual(st.get('dotfiles_deferred'), {'2': NOW}, label)
                self.assertEqual(rec['envs'][0]['FLEET_WATCH_DOTFILES_DEFERRED'], '2', label)

    def test_pass_budget_hold_writes_exemption(self):
        cfg = fleet_config(repos=(DOTFILES, REPO), local_host='coord', host_caps={'coord': 2, 'host-a': 4})
        real_now = time.time()
        st = {'issue_scan_backlog_sweep_at': real_now}
        persisted = []
        rec = run_wave(
            {DOTFILES: [make_issue(3, 'docs/c.md')], REPO: [make_issue(10, 'src/x.sh')]},
            config=cfg, state=st, now=real_now, elapsed=230.0, start_seconds=45.0,
            persist_state=lambda: persisted.append(dict(st.get('dotfiles_deferred') or {})),
        )
        self.assertIn('issue_start_budget=3', rec['bits'])
        self.assertEqual(st.get('dotfiles_deferred'), {'3': real_now})
        self.assertTrue(any(snap.get('3') == real_now for snap in persisted), persisted)

        ready_dot = [{'number': 3, 'labels': [{'name': 'ready-for-agent'}], 'title': 'dot', 'body': '## Acceptance\n- x', 'comments': []}]
        allowed = self._run_refuse_before_dotfiles(ready_dot, open_prs=[], state_data=st)
        self.assertEqual(allowed.returncode, 0, allowed.stderr)

    def test_worker_startup_checks_open_prs_and_env_exemption_without_local_state_file(self):
        ready_one = [{'number': 1, 'labels': [{'name': 'ready-for-agent'}], 'title': 'dot1', 'body': '## Acceptance\n- x', 'comments': []}]
        ready_two = ready_one + [{'number': 2, 'labels': [{'name': 'ready-for-agent'}], 'title': 'dot2', 'body': '## Acceptance\n- y', 'comments': []}]

        open_pr_body = [{'number': 101, 'state': 'OPEN', 'headRefName': 'feat-x', 'body': 'Closes #1\n'}]
        res_open = self._run_refuse_before_dotfiles(ready_one, open_prs=open_pr_body, state_data=None)
        self.assertEqual(res_open.returncode, 0, res_open.stderr)

        open_pr_branch = [{'number': 102, 'state': 'OPEN', 'headRefName': 'mingster/issue-1', 'body': 'work\n'}]
        res_branch = self._run_refuse_before_dotfiles(ready_one, open_prs=open_pr_branch, state_data=None)
        self.assertEqual(res_branch.returncode, 0, res_branch.stderr)

        closed_pr = [{'number': 103, 'state': 'CLOSED', 'headRefName': 'issue-1', 'body': 'Closes #1\n'}]
        res_closed = self._run_refuse_before_dotfiles(ready_one, open_prs=closed_pr, state_data=None)
        self.assertNotEqual(res_closed.returncode, 0, 'closed PR must not exempt runnable dotfiles issue')
        self.assertIn('dotfiles issue #1 is ready and not started', res_closed.stderr)

        res_env = self._run_refuse_before_dotfiles(
            ready_one, open_prs=[], state_data=None, extra_env={'FLEET_WATCH_DOTFILES_DEFERRED': '1'},
        )
        self.assertEqual(res_env.returncode, 0, res_env.stderr)

        res_mixed = self._run_refuse_before_dotfiles(ready_two, open_prs=open_pr_body, state_data=None)
        self.assertNotEqual(res_mixed.returncode, 0, 'second runnable dotfiles issue without PR must still block')
        self.assertIn('#2', res_mixed.stderr)
        self.assertNotIn('#1', res_mixed.stderr)

    def test_due_fix_round_still_blocks_other_repo_and_clears_stale_exemption(self):
        head_sha = 'b' * 40
        fix_ready_one = [{
            'number': 1, 'labels': [{'name': 'ready-for-agent'}], 'title': 'dot1',
            'body': '## Fix round\n- Fix review finding\n\n## Acceptance\n- x', 'comments': [],
        }]
        due_pr = {
            'number': 101, 'state': 'OPEN', 'isDraft': False,
            'headRefName': 'issue-1', 'headRefOid': head_sha,
            'body': 'Closes #1\n', 'labels': [],
            'statusCheckRollup': [{'name': 'Review', 'status': 'COMPLETED', 'conclusion': 'FAILURE'}],
            'comments': [{'body': 'Review: FAIL\nHead: %s\nClass: mechanical\n' % head_sha}],
        }
        # Due fix round (no worker, not held, not seen, not capped) must STILL enforce dotfiles-first.
        refused_due = self._run_refuse_before_dotfiles(fix_ready_one, open_prs=[due_pr], state_data=None)
        self.assertNotEqual(refused_due.returncode, 0, 'due fix round must still block non-dotfiles start')
        self.assertIn('dotfiles issue #1 is ready and not started', refused_due.stderr)

        # Held fix round (needs-elon) is skipped and must NOT block non-dotfiles start.
        held_pr = dict(due_pr, labels=[{'name': 'needs-elon'}])
        allowed_held = self._run_refuse_before_dotfiles(fix_ready_one, open_prs=[held_pr], state_data=None)
        self.assertEqual(allowed_held.returncode, 0, allowed_held.stderr)

        # Stale dotfiles_deferred exemption clears as soon as the issue becomes runnable again (before start_worker runs).
        cfg = fleet_config(repos=(DOTFILES, REPO), local_host='coord', host_caps={'coord': 2, 'host-a': 4})
        st = {'issue_scan_backlog_sweep_at': NOW, 'dotfiles_deferred': {'1': NOW - 60}}
        persisted = []
        seen_during_start = []
        run_wave(
            {DOTFILES: [make_issue(1, 'docs/a.md', extra_body='## Fix round\n- Fix review finding')], REPO: []},
            config=cfg, state=st, now=NOW, elapsed=20.0, start_seconds=20.0,
            pr_fetch=lambda r: [due_pr] if r == DOTFILES else [],
            reply=lambda _cmd: (seen_during_start.append(dict(st.get('dotfiles_deferred') or {})), 0)[1],
            persist_state=lambda: persisted.append(dict(st.get('dotfiles_deferred') or {})),
        )
        self.assertEqual(seen_during_start, [{}])
        self.assertNotIn('1', st.get('dotfiles_deferred') or {})
        self.assertTrue(any('1' not in snap for snap in persisted), persisted)

    def test_negative_path_runnable_dotfiles_issue_still_blocks_other_repo(self):
        ready_one = [{'number': 1, 'labels': [{'name': 'ready-for-agent'}], 'title': 'dot1', 'body': '## Acceptance\n- x', 'comments': []}]
        with tempfile.TemporaryDirectory() as cache_tmp:
            refused = self._run_refuse_before_dotfiles(
                ready_one, open_prs=[], state_data=None, extra_env={'GH_REST_CACHE_DIR': cache_tmp},
            )
            self.assertTrue(
                list(Path(cache_tmp).glob('*.json')),
                'expected REST ETag cache files in isolated GH_REST_CACHE_DIR',
            )
        self.assertNotEqual(refused.returncode, 0, 'runnable dotfiles issue must still enforce dotfiles-first')
        self.assertIn('dotfiles issue #1 is ready and not started', refused.stderr)

        cfg = fleet_config(repos=(DOTFILES, REPO), local_host='coord', host_caps={'coord': 2, 'host-a': 4})
        st = {'issue_scan_backlog_sweep_at': NOW}
        rec = run_wave(
            {DOTFILES: [make_issue(1, 'docs/a.md')], REPO: [make_issue(10, 'src/x.sh')]},
            config=cfg, state=st, now=NOW, elapsed=20.0, start_seconds=20.0,
        )
        self.assertIn('issue_start=1', rec['bits'])
        self.assertNotIn('1', st.get('dotfiles_deferred') or {})


class DotfilesFirstCooldownExemption(unittest.TestCase):
    """#3431: a dotfiles issue skipped by the scan, or held for an Antigravity sign-in, never blocks the other repos."""

    READY_ONE = {'number': 1, 'labels': [{'name': 'ready-for-agent'}], 'title': 'dot1', 'body': '## Acceptance\n- x', 'comments': []}
    READY_TWO = dict(READY_ONE, number=2, title='dot2')

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()
        self.now = time.time()
        self.persisted = []

    def _skip_cases(self):
        """(skip reason, seeded state, dotfiles PR list) for each scan skip of dotfiles #1."""
        park_key = fw.park_id('issue', DOTFILES, 1, make_issue(1).get('updatedAt') or '')
        recent = {'issue_scan_started': {DOTFILES: [1]}, 'issue_scan_started_at': {DOTFILES: {'1': self.now - 60}}}
        return (
            ('starting', recent, []),
            ('parked', {'parked': {park_key: {'kind': 'issue', 'repo': DOTFILES, 'issue': 1}}}, []),
            ('pr_list_unreadable', recent, None),
        )

    def _wave(self, state, dotfiles_prs=(), dotfiles=(1,), **kwargs):
        cfg = kwargs.pop('config', None) or fleet_config(repos=(DOTFILES, REPO), host_caps={'coord': 2, 'host-a': 4})
        state.setdefault('issue_scan_backlog_sweep_at', self.now)
        return run_wave(
            {DOTFILES: [make_issue(n, 'docs/%d.md' % n) for n in dotfiles], REPO: [make_issue(10, 'src/x.sh')]},
            config=cfg, state=state, now=self.now, elapsed=20.0, start_seconds=20.0,
            pr_fetch=lambda r: dotfiles_prs if r == DOTFILES else [],
            persist_state=lambda: self.persisted.append(dict(state.get('dotfiles_deferred') or {})),
            **kwargs,
        )

    def _refuse(self, ready, state):
        # Only the exemption record, so a start this pass made cannot be what lets the other repo through.
        return run_refuse_before_dotfiles(ready, state_data={'dotfiles_deferred': state.get('dotfiles_deferred') or {}})

    def test_scan_skip_writes_exemption_and_other_repo_starts(self):
        for reason, seeded, prs in self._skip_cases():
            with self.subTest(skip=reason):
                self.persisted.clear()
                st = json.loads(json.dumps(seeded))
                rec = self._wave(st, prs)
                self.assertEqual(st['issue_scan_skips'][DOTFILES]['1']['reason'], reason)
                self.assertEqual(st.get('dotfiles_deferred'), {'1': self.now})
                self.assertIn({'1': self.now}, self.persisted)
                self.assertNotIn('issue_start=1', rec['bits'])
                self.assertIn('issue_start=10', rec['bits'])
                self.assertEqual(rec['envs'][0]['FLEET_WATCH_DOTFILES_DEFERRED'], '1')
                allowed = self._refuse([self.READY_ONE], st)
                self.assertEqual(allowed.returncode, 0, allowed.stderr)

    def test_agy_signin_hold_writes_exemption_and_other_repo_starts(self):
        # One local seat, so the other repo starts in a later wave than the held dotfiles start.
        cfg = fleet_config(repos=(DOTFILES, REPO), host_caps={'coord': 1})
        st = {}
        rec = self._wave(
            st, config=cfg,
            reply=lambda cmd: fw.BabysitStartResult(fw.AGY_SIGNIN_HELD_EXIT, 'agy-signin: host=coord notify')
            if flag(cmd, '--title').startswith('#1|') else 0,
        )
        self.assertIn('issue_start_agy_signin=1', rec['bits'])
        self.assertEqual(st.get('dotfiles_deferred'), {'1': self.now})
        self.assertIn({'1': self.now}, self.persisted)
        self.assertIn('issue_start=10', rec['bits'])
        self.assertIsNone(rec['envs'][1]['FLEET_WATCH_DOTFILES_LANE'])
        self.assertEqual(rec['envs'][1]['FLEET_WATCH_DOTFILES_DEFERRED'], '1')
        allowed = self._refuse([self.READY_ONE], st)
        self.assertEqual(allowed.returncode, 0, allowed.stderr)

    def test_negative_path_eligible_dotfiles_issue_gets_no_exemption_and_goes_first(self):
        # The restart grace is over, so the same started record no longer skips the issue.
        started_at = self.now - fw.ISSUE_RESTART_GRACE_SECONDS
        st = {'issue_scan_started': {DOTFILES: [1]}, 'issue_scan_started_at': {DOTFILES: {'1': started_at}}}
        rec = self._wave(st, config=fleet_config(repos=(DOTFILES, REPO), host_caps={'coord': 1}))
        self.assertTrue(flag(rec['commands'][0], '--title').startswith('#1|'), rec['commands'])
        self.assertIn('issue_start=1', rec['bits'])
        self.assertFalse(st.get('dotfiles_deferred'))
        self.assertFalse(any(self.persisted), self.persisted)
        refused = self._refuse([self.READY_ONE], st)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn('dotfiles issue #1 is ready and not started', refused.stderr)

    def test_negative_path_runnable_dotfiles_issue_still_blocks_beside_a_skipped_one(self):
        for reason, seeded, prs in self._skip_cases():
            with self.subTest(skip=reason):
                st = json.loads(json.dumps(seeded))
                rec = self._wave(st, prs, dotfiles=(1, 2))
                if reason == 'pr_list_unreadable':
                    # #3533 supersedes #3259 on unreadable PR fetch: hold all starts in that repo, not only restarts.
                    self.assertEqual(st.get('dotfiles_deferred'), {'1': self.now, '2': self.now})
                    self.assertIn('issue_restart_skipped=1:pr_list', rec['bits'])
                    self.assertIn('issue_start_skipped=2:pr_list', rec['bits'])
                    self.assertIn('issue_start=10', rec['bits'])
                    self.assertTrue(flag(rec['commands'][0], '--title').startswith('#10|'), rec['commands'])
                    continue
                self.assertEqual(st.get('dotfiles_deferred'), {'1': self.now})
                self.assertTrue(flag(rec['commands'][0], '--title').startswith('#2|'), rec['commands'])
                refused = self._refuse([self.READY_ONE, self.READY_TWO], st)
                self.assertNotEqual(refused.returncode, 0)
                self.assertIn('dotfiles issue #2 is ready and not started', refused.stderr)


class RefillNothingLeftBackoffAndNotice(unittest.TestCase):
    """#3489: per-repo nothing-left count, 1h backoff, HIGH urgent notice, wake triggers, and negative paths."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    @staticmethod
    def _open_issue(number, labels, body='', updated_at='2027-01-01T00:00:00Z'):
        return {
            'number': number,
            'title': 'Issue #%d' % number,
            'body': body,
            'updatedAt': updated_at,
            'labels': [{'name': lbl} for lbl in labels],
        }

    @staticmethod
    def _done(dispatch_id, body='Refill: nothing left', outcome='succeeded', msg_id='m1'):
        return {
            'id': msg_id,
            'type': 'worker_done',
            'body': body,
            'payload': {'dispatchId': dispatch_id, 'outcome': outcome},
        }

    @staticmethod
    def _high_refill_notices(rec):
        return [n for n in rec['notices'] if n.startswith('HIGH refill-nothing-left:')]

    def test_two_nothing_left_reports_with_own_edits_trigger_backoff_and_hourly_high_notice(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'app'
            root.mkdir()
            cfg = fleet_config(repos=(REPO,), repo_roots={REPO: str(root)})
            open_rows = [
                self._open_issue(10, ('owner', 'P1'), 'Decide billing plan.'),
                self._open_issue(11, ('owner', 'P0'), 'Waiting on: Apple App Review since 2026-12-01'),
                self._open_issue(12, ('blocked', 'P0'), 'Blocked by: #99'),
                self._open_issue(13, ('needs-triage', 'P2'), 'Check cache.'),
            ]
            open_prs = [{'number': 501, 'state': 'OPEN', 'isDraft': False, 'headRefName': 'feat-a', 'headRefOid': 'aaa', 'comments': [{'body': 'Checks: PASS head=aaa'}]}]
            st = {}

            with patch.object(fw, 'fetch_refill_backlog', side_effect=AssertionError('must not make extra gh call')):
                # Start refill #1.
                rec1 = run_wave(
                    {REPO: []}, config=cfg, state=st, now=NOW,
                    reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_1'),
                    list_open=lambda _r: list(open_rows),
                    pr_fetch=lambda _r: list(open_prs),
                )
                self.assertIn('backlog_sweep_start=architect-pm', rec1['bits'])

                # Refill #1 comments on and relabels already-open #13 before reporting nothing left.
                open_rows[3] = self._open_issue(13, ('blocked', 'P2'), 'Blocked by: #99', updated_at='2027-01-01T00:05:00Z')
                rec2 = run_wave(
                    {REPO: []}, config=cfg, state=st, now=NOW + 180,
                    messages=[self._done('ctx_1', msg_id='m1')],
                    reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_2'),
                    list_open=lambda _r: list(open_rows),
                    pr_fetch=lambda _r: list(open_prs),
                )
                # Count increments to 1 despite refill's own comment/label edit; no HIGH notice on count=1; refill #2 starts.
                self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 1)
                self.assertEqual(self._high_refill_notices(rec2), [])
                self.assertIn('backlog_sweep_start=architect-pm', rec2['bits'])

                # Refill #2 also edits #10 timestamp before reporting nothing left -> count hits 2 -> immediate HIGH + 1h backoff.
                open_rows[0] = self._open_issue(10, ('owner', 'P1'), 'Decide billing plan.', updated_at='2027-01-01T00:10:00Z')
                rec3 = run_wave(
                    {REPO: []}, config=cfg, state=st, now=NOW + 240,
                    messages=[self._done('ctx_2', msg_id='m2')],
                    list_open=lambda _r: list(open_rows),
                    pr_fetch=lambda _r: list(open_prs),
                )
                self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2)
                self.assertIn('backlog_sweep_skip_backoff', rec3['bits'])
                self.assertEqual(rec3['commands'], [])
                high3 = self._high_refill_notices(rec3)
                self.assertEqual(len(high3), 1, rec3['notices'])
                self.assertIn(REPO, high3[0])
                self.assertIn('ready_supply=0', high3[0])
                self.assertIn('floor=12', high3[0])
                self.assertIn('2 times in a row', high3[0])
                self.assertIn('owner to ask (#10): gh issue list --repo acme/app --state open --label owner', high3[0])
                self.assertNotIn('#11', high3[0])
                self.assertIn('blocked (#12, #13): gh issue list --repo acme/app --state open --label blocked', high3[0])

                # 30 minutes later: still in 1h backoff and no second HIGH notice.
                rec4 = run_wave(
                    {REPO: []}, config=cfg, state=st, now=NOW + 180 + 1800,
                    list_open=lambda _r: list(open_rows),
                    pr_fetch=lambda _r: list(open_prs),
                )
                self.assertIn('backlog_sweep_skip_backoff', rec4['bits'])
                self.assertEqual(rec4['commands'], [])
                self.assertEqual(self._high_refill_notices(rec4), [])

                # 59m59s after Refill #2 start: still backed off.
                rec5 = run_wave(
                    {REPO: []}, config=cfg, state=st, now=NOW + 180 + 3599,
                    list_open=lambda _r: list(open_rows),
                    pr_fetch=lambda _r: list(open_prs),
                )
                self.assertIn('backlog_sweep_skip_backoff', rec5['bits'])
                self.assertEqual(rec5['commands'], [])

                # At 1h after Refill #2 start (NOW + 180 + 3600): refill #3 can start; HIGH notice still waits until 1h after alert.
                rec6 = run_wave(
                    {REPO: []}, config=cfg, state=st, now=NOW + 180 + 3600,
                    reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_3'),
                    list_open=lambda _r: list(open_rows),
                    pr_fetch=lambda _r: list(open_prs),
                )
                self.assertIn('backlog_sweep_start=architect-pm', rec6['bits'])
                self.assertEqual(self._high_refill_notices(rec6), [])

                # At 1h after first HIGH notice (NOW + 240 + 3600) with refill #3 also reporting nothing left: count=3 and hourly HIGH fires.
                rec7 = run_wave(
                    {REPO: []}, config=cfg, state=st, now=NOW + 240 + 3600,
                    messages=[self._done('ctx_3', msg_id='m3')],
                    list_open=lambda _r: list(open_rows),
                    pr_fetch=lambda _r: list(open_prs),
                )
                self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 3)
                high7 = self._high_refill_notices(rec7)
                self.assertEqual(len(high7), 1, rec7['notices'])
                self.assertIn('3 times in a row', high7[0])
                self.assertIn('backlog_sweep_skip_backoff', rec7['bits'])

    def test_wake_triggers_clear_count_and_backoff_but_keep_normal_timer(self):
        cases = ('pr_closed', 'open_issue_closed', 'new_issue', 'spec_changed')
        for trigger in cases:
            with self.subTest(trigger=trigger):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp) / 'app'
                    spec_dir = root / 'docs' / 'intent' / 'feat-a'
                    spec_dir.mkdir(parents=True)
                    spec_file = spec_dir / 'spec.md'
                    spec_file.write_text('Status: Proposed\n', encoding='utf-8')
                    cfg = fleet_config(repos=(REPO,), repo_roots={REPO: str(root)})
                    open_rows = [
                        self._open_issue(10, ('status:進行中', 'P1'), 'In flight.'),
                        self._open_issue(20, ('blocked', 'P1'), 'Blocked by: #10'),
                    ]
                    open_prs = [{'number': 501, 'state': 'OPEN', 'isDraft': False, 'headRefName': 'feat-a', 'headRefOid': 'aaa', 'comments': [{'body': 'Checks: PASS head=aaa'}]}]
                    # Seed state after Refill #2 started at NOW and finished at NOW+30 with count=2.
                    snap = fw.capture_refill_inputs_snapshot(
                        cfg, [REPO], open_rows_by_repo={REPO: open_rows}, prs_by_repo={REPO: open_prs},
                    )
                    st = {
                        'issue_scan_backlog_sweep_at': NOW,
                        'issue_scan_backlog_sweep_repo_at': {REPO: NOW},
                        'issue_scan_backlog_sweep_finished_repo_at': {REPO: NOW},
                        'issue_scan_backlog_sweep_exhausted': {
                            REPO: {'count': 2, 'at': NOW + 30, 'dispatch_id': 'ctx_2', 'snapshot': snap, 'alerted_at': NOW + 30},
                        },
                    }

                    if trigger == 'pr_closed':
                        open_prs = []
                    elif trigger == 'open_issue_closed':
                        open_rows = [open_rows[1]]  # status:進行中 issue #10 closed
                    elif trigger == 'new_issue':
                        open_rows = open_rows + [self._open_issue(30, ('needs-triage', 'P1'), 'New ticket.')]
                    elif trigger == 'spec_changed':
                        spec_file.write_text('Status: Accepted\n', encoding='utf-8')

                    # At NOW + 60 (< 120s normal under-floor timer): count & backoff clear, but refill still waits for normal timer!
                    rec_early = run_wave(
                        {REPO: []}, config=cfg, state=st, now=NOW + 60,
                        list_open=lambda _r: list(open_rows),
                        pr_fetch=lambda _r: list(open_prs),
                    )
                    self.assertNotIn('issue_scan_backlog_sweep_exhausted', st, trigger)
                    self.assertIn('backlog_sweep_skip_recent', rec_early['bits'], trigger)
                    self.assertEqual(rec_early['commands'], [], trigger)
                    self.assertEqual(self._high_refill_notices(rec_early), [], trigger)

                    # At NOW + 120 (normal timer elapsed): refill starts!
                    rec_due = run_wave(
                        {REPO: []}, config=cfg, state=st, now=NOW + 120,
                        reply=lambda _c: fw.BabysitStartResult(0, '', 'ctx_wake'),
                        list_open=lambda _r: list(open_rows),
                        pr_fetch=lambda _r: list(open_prs),
                    )
                    self.assertIn('backlog_sweep_start=architect-pm', rec_due['bits'], trigger)

    def test_negative_paths_failed_report_above_floor_already_open_edit_and_list_failures(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'app'
            root.mkdir()
            cfg = fleet_config(repos=(REPO,), repo_roots={REPO: str(root)})
            open_rows = [
                self._open_issue(10, ('owner', 'P1'), 'Waiting on: vendor@example.com'),
                self._open_issue(20, ('blocked', 'P1'), 'Blocked by: #99'),
            ]
            open_prs = [{'number': 600, 'state': 'OPEN', 'isDraft': False, 'headRefName': 'b', 'headRefOid': 'bbb', 'comments': [{'body': 'Checks: PASS head=bbb'}]}]
            snap = fw.capture_refill_inputs_snapshot(
                cfg, [REPO], open_rows_by_repo={REPO: open_rows}, prs_by_repo={REPO: open_prs},
            )

            # 1) Failed, stopped, or unreadable report when count=1 never increments to 2 and sends no HIGH notice.
            for label, outcome, body in (
                ('failed', 'failed', 'Refill: nothing left'),
                ('stopped', 'stopped', 'Refill: nothing left'),
                ('truncated_unread', 'succeeded', 'Checking...' + fw._TRUNCATED_SUFFIX),
                ('no_messages', 'succeeded', None),
            ):
                with self.subTest(bad_report=label):
                    st = {
                        'issue_scan_backlog_sweep_at': NOW,
                        'issue_scan_backlog_sweep_repo_at': {REPO: NOW},
                        'issue_scan_backlog_sweep_runs': {REPO: {'dispatch_id': 'ctx_bad', 'started_at': NOW, 'repo': REPO}},
                        'issue_scan_backlog_sweep_exhausted': {
                            REPO: {'count': 1, 'at': NOW - 300, 'dispatch_id': 'ctx_1', 'snapshot': snap},
                        },
                    }
                    worker = {'dispatchId': 'ctx_bad', 'state': outcome, 'terminalState': 'released', '_task_title': '#0|architect-pm'}
                    msgs = [] if body is None else [self._done('ctx_bad', body=body, outcome=outcome)]
                    rec = run_wave(
                        {REPO: []}, config=cfg, state=st, now=NOW + 60,
                        workers=[worker], messages=msgs,
                        list_open=lambda _r: list(open_rows),
                        pr_fetch=lambda _r: list(open_prs),
                    )
                    self.assertEqual(st['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 1, label)
                    self.assertEqual(self._high_refill_notices(rec), [], label)

            # 2) At or above the floor: count=2 emits no HIGH notice.
            st_above = {
                'issue_scan_backlog_sweep_at': NOW,
                'issue_scan_backlog_sweep_repo_at': {REPO: NOW},
                'issue_scan_backlog_sweep_exhausted': {
                    REPO: {'count': 2, 'at': NOW, 'dispatch_id': 'ctx_2', 'snapshot': snap},
                },
            }
            ready_12 = [make_issue(100 + i, 'src/f_%d.sh' % i) for i in range(12)]
            open_12 = list(open_rows) + ready_12
            st_above['issue_scan_backlog_sweep_exhausted'][REPO]['snapshot'] = fw.capture_refill_inputs_snapshot(
                cfg, [REPO], open_rows_by_repo={REPO: open_12}, prs_by_repo={REPO: open_prs},
            )
            rec_above = run_wave(
                {REPO: ready_12}, config=cfg, state=st_above, now=NOW + 60,
                list_open=lambda _r: list(open_12),
                pr_fetch=lambda _r: list(open_prs),
            )
            self.assertEqual(self._high_refill_notices(rec_above), [], rec_above['notices'])
            self.assertEqual(st_above['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2)

            # 3) Comment or label change on already-open issue does not clear count or backoff.
            st_edit = {
                'issue_scan_backlog_sweep_at': NOW,
                'issue_scan_backlog_sweep_repo_at': {REPO: NOW},
                'issue_scan_backlog_sweep_exhausted': {
                    REPO: {'count': 2, 'at': NOW, 'dispatch_id': 'ctx_2', 'snapshot': snap, 'alerted_at': NOW},
                },
            }
            edited_rows = [
                self._open_issue(10, ('owner', 'P0'), 'Waiting on: vendor@example.com\nAdded comment.', updated_at='2027-01-01T01:00:00Z'),
                self._open_issue(20, ('needs-triage', 'P1'), 'Relabeled by refill.', updated_at='2027-01-01T01:00:00Z'),
            ]
            rec_edit = run_wave(
                {REPO: []}, config=cfg, state=st_edit, now=NOW + 600,
                list_open=lambda _r: list(edited_rows),
                pr_fetch=lambda _r: list(open_prs),
            )
            self.assertEqual(st_edit['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2)
            self.assertIn('backlog_sweep_skip_backoff', rec_edit['bits'])

            # 4) Failed open issue list, failed ready issue list, or failed PR list keeps count and backoff as they were.
            for fail_kind in ('list_open_failed', 'list_issues_failed', 'pr_list_failed'):
                with self.subTest(fail_kind=fail_kind):
                    st_fail = {
                        'issue_scan_backlog_sweep_at': NOW,
                        'issue_scan_backlog_sweep_repo_at': {REPO: NOW},
                        'issue_scan_backlog_sweep_exhausted': {
                            REPO: {'count': 2, 'at': NOW, 'dispatch_id': 'ctx_2', 'snapshot': snap, 'alerted_at': NOW},
                        },
                    }
                    with patch.object(fw, 'fetch_refill_backlog', side_effect=AssertionError('must not make extra gh call')):
                        rec_fail = run_wave(
                            {REPO: None if fail_kind == 'list_issues_failed' else []},
                            config=cfg, state=st_fail, now=NOW + 600,
                            list_open=(lambda _r: None) if fail_kind == 'list_open_failed' else (lambda _r: []),
                            pr_fetch=(lambda _r: None) if fail_kind == 'pr_list_failed' else (lambda _r: []),
                        )
                    self.assertEqual(st_fail['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2, fail_kind)
                    self.assertEqual(rec_fail['commands'], [], fail_kind)


if __name__ == '__main__':
    unittest.main()
