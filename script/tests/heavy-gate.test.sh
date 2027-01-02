#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# Exercise the command boundary with isolated home directories and sensor readings.
set -euo pipefail
# The heavy-gate lock lives under $HOME/.cache/heavy-gate. A temp HOME keeps this test off the host's real lock (#1414).
export ASDF_DATA_DIR="${ASDF_DATA_DIR:-$HOME/.asdf}"
HOME=$(mktemp -d)
export HOME
trap 'rm -rf "$HOME"' EXIT
python3 - "$(cd "$(dirname "$0")/.." && pwd)" <<'PY'
import contextlib, importlib.util, io, json, os, pathlib, select, shutil, signal, subprocess, sys, tempfile, time, unittest
from unittest import mock

scripts = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location('heavy_gate', scripts/'heavy-gate.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class GateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.reading = self.root/'sample'
        self.reading.write_text('0 90')
        reader = self.root/'reader'
        reader.write_text('''#!/usr/bin/env bash
case "$1" in
  hardware) printf '%s\\n' "${HEAVY_GATE_HARDWARE:-12 8 1000000000}" ;;
  model) printf 'fixture\\n' ;;
  *) IFS= read -r reading < "$HEAVY_GATE_SAMPLE"; printf '%s\\n' "$reading" ;;
esac
''')
        reader.chmod(0o755)
        self.env = dict(os.environ, HOME=str(self.root), HEAVY_GATE_READER=str(reader),
                        HEAVY_GATE_SAMPLE=str(self.reading), HEAVY_GATE_POLL_SECONDS='0.05')
        for name in ('ORCA_DISPATCH_ID', 'ORCA_TERMINAL_HANDLE', 'HEAVY_GATE_DISPATCH_ID'):
            self.env.pop(name, None)  # a worker's own identity must not make these gates register a job (#2476)
        self.processes = []
        self.addCleanup(self.stop)

    def stop(self):
        for p in self.processes:
            if p.poll() is None:
                p.terminate()
            p.communicate(timeout=8)

    def config(self, slots=2, load=12):
        path = self.root/'.config/heavy-gate/slots.conf'
        path.parent.mkdir(parents=True, exist_ok=True)
        import hashlib, json
        digest = hashlib.sha256(json.dumps({'hw.model': 'fixture', 'hw.ncpu': 12, 'hw.memsize': 1024 ** 3}, sort_keys=True).encode()).hexdigest()
        path.write_text(f'slots={slots}\nload_max={load}\n# fingerprint={digest}\n')
        return path

    def set_reading(self, value):
        temporary = self.reading.with_suffix('.tmp')
        temporary.write_text(value)
        temporary.replace(self.reading)

    def run_gate(self, command, weight=1, gate_class=None, memory=None, env_memory=None, measure=False):
        env = dict(self.env, HEAVY_GATE_CLASS=gate_class) if gate_class else dict(self.env)
        if env_memory is not None:
            env['HEAVY_GATE_MEMORY_MB'] = str(env_memory)
        flag = ['--memory-mb', str(memory)] if memory is not None else []
        admission = ['--measure'] if measure else ['--weight', str(weight)]
        p = subprocess.Popen(['bash', str(scripts/'heavy-gate.sh'), *admission, *flag, '--', *command],
                             env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(p)
        return p

    def release(self, label):
        (self.root/f'release-{label}').write_text('go')

    def job(self, label='job', delay=0.15, weight=1, gate_class=None, memory=None, env_memory=None, hold=False, wrap=None):
        # Independent append-only workload events reveal actual overlap.
        # hold=True keeps the job running until release(label), so no sleep can race its end.
        code = '''import os,sys,time
with open(sys.argv[1], 'a', buffering=1) as f:
 f.write(f'{time.time()} start {sys.argv[2]} {os.getpid()}\\n')
 if sys.argv[4]:
  while not os.path.exists(sys.argv[4]): time.sleep(0.02)
 else:
  time.sleep(float(sys.argv[3]))
 f.write(f'{time.time()} end {sys.argv[2]} {os.getpid()}\\n')
'''
        argv = [sys.executable, '-c', code, str(self.root/'events'), label, str(delay),
                str(self.root/f'release-{label}') if hold else '']
        return self.run_gate(wrap(argv) if wrap else argv, weight, gate_class, memory, env_memory)

    def wait_for(self, predicate):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(0.02)
        self.fail('timed out waiting for observable condition')

    def events(self):
        path = self.root/'events'
        return path.read_text().splitlines() if path.exists() else []

    def finish(self, p, status=0):
        out, err = p.communicate(timeout=10)
        self.assertEqual(p.returncode, status, out+err)
        return out, err

    def assert_overlap(self, weights, maximum):
        active = peak = 0
        for event in sorted(self.events(), key=lambda e: float(e.split()[0])):
            _, action, label, _ = event.split()
            active += weights[label] * (1 if action == 'start' else -1)
            peak = max(peak, active)
        self.assertEqual(active, 0)
        self.assertEqual(peak, maximum, self.events())

    def test_exit_code_and_argument_boundaries(self):
        self.finish(self.run_gate(['sh', '-c', 'test "$1" = "a b" || exit 9; exit 7', 'sh', 'a b']), 7)
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def cleanup_gate(self, error, states, failing_signal, status=0, ps_error=None, check_status=False, live_child=False):
        self.config(1)
        real_run = subprocess.run
        real_popen = subprocess.Popen
        group = []
        self.cleanup_stderr = io.StringIO()

        def killpg(pgid, sig):
            group[:] = [pgid]
            self.cleanup_pgid = pgid
            self.assertEqual(len(list((self.root/'.cache/heavy-gate').glob('slot-*'))), 1)
            if check_status:
                self.assertIn(f"heavy-gate: child exited with status {status}\n",
                              self.cleanup_stderr.getvalue())
            if sig == failing_signal:
                raise error

        def run(command, *args, **kwargs):
            if command[0] == 'ps':
                if ps_error:
                    raise ps_error
                # Include another group's live member: only this group matters.
                output = '1 2 0 0 S other\n' + ''.join(
                    f'{group[0]} {100+i} 1 501 {state} worker\n' for i, state in enumerate([] if isinstance(error, ProcessLookupError) else states))
                self.cleanup_rows = output.splitlines()[1:]
                return subprocess.CompletedProcess(command, 0, output, '')
            return real_run(command, *args, **kwargs)

        args = module.argparse.Namespace(weight=1, head_checks=False,
                                         command=['--', 'sh', '-c', f'exit {status}'])
        def popen(command, *a, **kw):
            proc = (mock.Mock(pid=987654, returncode=None) if live_child and command[len(command) - len(args.command[1:]):] == args.command[1:]
                    else real_popen(command, *a, **kw))
            if command[len(command) - len(args.command[1:]):] == args.command[1:]:
                group[:] = [proc.pid]
                self.cleanup_pgid = proc.pid
                if live_child:
                    proc.wait.side_effect = subprocess.TimeoutExpired(['fixture-child'], 1200)
            return proc

        with contextlib.redirect_stderr(self.cleanup_stderr), \
             mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(module.subprocess, 'Popen', side_effect=popen), \
             mock.patch.object(module.os, 'waitid', return_value=None, create=True), \
             mock.patch.object(module.os, 'killpg', side_effect=killpg) as signals, \
             mock.patch.object(module, 'stop_leftovers', return_value='fixture leftovers not stopped'), \
             mock.patch.object(module.subprocess, 'run', side_effect=run):
            if live_child:
                # No host process is launched: this is the still-running child seam.
                with self.assertRaises(PermissionError):
                    module.gate(args)
                result = None
            else:
                result = module.gate(args)
                signals.assert_not_called()
                if check_status:
                    self.assertIn(f'heavy-gate: child exited with status {status}\n',
                                  self.cleanup_stderr.getvalue())
            held = not isinstance(error, ProcessLookupError) and (ps_error or any(
                not state.startswith('Z') for state in states))
            original_pgid = self.cleanup_pgid
            original_rows = getattr(self, 'cleanup_rows', [])
            paths = list((self.root/'.cache/heavy-gate').glob('slot-*'))
            print(f'cleanup child_exit={status} gate_exit={result} held={len(paths)} '
                  f'signal={failing_signal} states={states} inspection_error={ps_error!r}', flush=True)
            self.assertEqual(len(paths), int(bool(held)))
            if held:
                # A quarantined token cannot authorize a nested command, even while
                # its original gate PID is still alive in this in-process fixture.
                self.env['HEAVY_GATE_TOKEN'] = (paths[0]/'token').read_text()
                with mock.patch.dict(os.environ, self.env, clear=True):
                    self.assertFalse(module.holds_slot())
                dead = subprocess.Popen(['true'])
                dead.wait()
                (paths[0]/'pid').write_text(str(dead.pid))
                marker = self.root/f'unexpected-admission-{original_pgid}-{failing_signal}'
                self.assertFalse(marker.exists(), 'each cleanup case starts with a fresh marker')
                claimant = module.argparse.Namespace(weight=1, head_checks=False,
                    command=['--', 'touch', str(marker)])
                # Interrupt at the first wait, with no test sleeps or retries.
                with mock.patch.object(module.time, 'sleep', side_effect=module.Interrupted(signal.SIGTERM)):
                    with self.assertRaises(module.Interrupted):
                        module.gate(claimant)
                self.assertFalse(marker.exists())
                self.assertTrue(paths[0].exists())
                # Unknown inspection holds; positive empty/zombie proof reclaims.
                ps_error = None
                states[:] = ['Z', 'Z+']
                self.assertEqual(module.gate(claimant), 0)
                self.assertTrue(marker.exists())
                self.assertFalse(paths[0].exists())
                self.env.pop('HEAVY_GATE_TOKEN')
            self.cleanup_pgid = original_pgid
            self.cleanup_rows = original_rows
        return result

    def test_completed_group_without_live_members_preserves_child_status(self):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            for states in ([], ['Z', 'Z+']):
                for status in (0, 7):
                    with self.subTest(signal=sig, states=states, status=status):
                        self.assertEqual(self.cleanup_gate(PermissionError(1, 'denied'),
                                                          states, sig, status), status)

    def test_completed_group_with_live_member_withholds_signal_and_reports_members(self):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            for status in (0, 7):
                with self.subTest(signal=sig, status=status):
                    self.assertEqual(self.cleanup_gate(PermissionError(1, 'denied'),
                                                      ['Z', 'S'], sig, status), status)
                    diagnostic = self.cleanup_stderr.getvalue()
                    self.assertIn(f'pgid={self.cleanup_pgid}', diagnostic)
                    self.assertIn('signal withheld', diagnostic)
                    for row in self.cleanup_rows:
                        self.assertIn(row, diagnostic)
                    self.assertNotIn('other', diagnostic)

    def test_live_child_cleanup_error_reraises(self):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            with self.subTest(signal=sig):
                self.cleanup_gate(PermissionError(1, 'denied'), ['S'], sig, live_child=True)

    def test_reaped_or_unknown_generation_never_signals_recorded_group(self):
        # A live pid equal to a reaped leader's pgid is a reused group: nothing is signalled and the slot is freed (#2821).
        self.config(1)
        for reaped, inspection, snapshot_error in (
                (True, None, None), (False, ChildProcessError(), None),
                (False, PermissionError('unknown child'), None),
                (False, None, subprocess.TimeoutExpired(['ps'], 3))):
            with self.subTest(reaped=reaped, inspection=inspection, snapshot_error=snapshot_error):
                shutil.rmtree(self.root/'.cache/heavy-gate', ignore_errors=True)
                proc = mock.Mock(pid=987654, returncode=7 if reaped else None)
                proc.wait.return_value = 7
                args = module.argparse.Namespace(weight=1, head_checks=False,
                                                 command=['--', 'fixture'])
                real_popen, real_run = subprocess.Popen, subprocess.run
                def run(command, *a, **kw):
                    if command[0] == 'ps':
                        if snapshot_error:
                            raise snapshot_error
                        return subprocess.CompletedProcess(command, 0,
                            '987654 987654 1 501 S reused-worker\n', '')
                    return real_run(command, *a, **kw)
                with mock.patch.dict(os.environ, self.env, clear=True), \
                     mock.patch.object(module.subprocess, 'Popen', side_effect=lambda command, *a, **kw:
                         proc if command[-1:] == ['fixture'] else real_popen(command, *a, **kw)), \
                     mock.patch.object(module.subprocess, 'run', side_effect=run), \
                     mock.patch.object(module.os, 'waitid', side_effect=inspection, create=True), \
                     mock.patch.object(module.os, 'kill') as kill, \
                     mock.patch.object(module.os, 'killpg') as killpg:
                    self.assertEqual(module.gate(args), 7)
                    killpg.assert_not_called()
                    self.assertFalse([call for call in kill.call_args_list if call.args[1] != 0])
                    self.assertEqual(bool(list((self.root/'.cache/heavy-gate').glob('slot-*'))), not reaped)

    def test_each_signal_requires_fresh_unreaped_child_authorization(self):
        self.config(1)
        proc = mock.Mock(pid=987654, returncode=None)
        proc.wait.return_value = 7
        args = module.argparse.Namespace(weight=1, head_checks=False, command=['--', 'fixture'])
        real_popen, real_run = subprocess.Popen, subprocess.run
        def run(command, *a, **kw):
            if command[0] == 'ps':
                return subprocess.CompletedProcess(command, 0,
                    '987654 987654 1 501 S fixture-worker\n', '')
            return real_run(command, *a, **kw)
        import itertools
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(module.subprocess, 'Popen', side_effect=lambda command, *a, **kw:
                 proc if command[-1:] == ['fixture'] else real_popen(command, *a, **kw)), \
             mock.patch.object(module.subprocess, 'run', side_effect=run), \
             mock.patch.object(module.time, 'monotonic', side_effect=itertools.count(step=4)), \
             mock.patch.object(module.os, 'waitid', side_effect=[None, ChildProcessError('generation lost')], create=True), \
             mock.patch.object(module.os, 'killpg') as killpg:
            self.assertEqual(module.gate(args), 7)
            killpg.assert_called_once_with(987654, signal.SIGTERM)
            self.assertTrue(list((self.root/'.cache/heavy-gate').glob('slot-*')))

    def test_missing_waitid_still_delivers_term_to_live_group(self):
        self.config(1)
        proc = mock.Mock(pid=987654, returncode=None)
        proc.wait.return_value = 7
        args = module.argparse.Namespace(weight=1, head_checks=False, command=['--', 'fixture'])
        real_popen, real_run = subprocess.Popen, subprocess.run
        gate_pgid = os.getpid()
        term_sent = []

        def killpg(pgid, sig):
            term_sent.append(sig)

        def run(command, *a, **kw):
            if command[0] == 'ps':
                state = 'Z' if term_sent else 'S'
                if len(command) > 1 and command[1] == '-p':
                    return subprocess.CompletedProcess(
                        command, 0, f'987654 987654 {gate_pgid} {state}\n', '')
                return subprocess.CompletedProcess(
                    command, 0, f'987654 987654 {gate_pgid} 501 {state} fixture-worker\n', '')
            return real_run(command, *a, **kw)

        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(module.subprocess, 'Popen', side_effect=lambda command, *a, **kw:
                 proc if command[-1:] == ['fixture'] else real_popen(command, *a, **kw)), \
             mock.patch.object(module.subprocess, 'run', side_effect=run), \
             mock.patch.object(module.os, 'waitid', None, create=True), \
             mock.patch.object(module.os, 'killpg', side_effect=killpg) as killpg_mock:
            self.assertEqual(module.gate(args), 7)
            killpg_mock.assert_any_call(987654, signal.SIGTERM)
            self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def test_group_publication_failure_never_runs_command(self):
        self.config(1)
        real_write = pathlib.Path.write_text
        ran = self.root/'ran'
        def write(path, text, *args, **kwargs):
            if path.name == 'groups':
                raise OSError('fixture ledger publication failed')
            return real_write(path, text, *args, **kwargs)
        args = module.argparse.Namespace(weight=1, head_checks=False,
                                         command=['--', 'touch', str(ran)])
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(pathlib.Path, 'write_text', new=write):
            with self.assertRaises(OSError):
                module.gate(args)
        time.sleep(0.5)
        self.assertFalse(ran.exists())
        paths = list((self.root/'.cache/heavy-gate').glob('slot-*'))
        self.assertEqual(len(paths), 1)
        with mock.patch.dict(os.environ, dict(self.env,
                             HEAVY_GATE_TOKEN=(paths[0]/'token').read_text()), clear=True):
            self.assertFalse(module.holds_slot())
        dead = subprocess.Popen(['true'])
        dead.wait()
        (paths[0]/'pid').write_text(str(dead.pid))
        with mock.patch.dict(os.environ, self.env, clear=True):
            self.assertTrue(module.Slots(1).claim(1))

    def test_gate_killed_before_publication_is_reclaimed(self):
        self.config(1)
        with mock.patch.dict(os.environ, self.env, clear=True):
            dying = module.Slots(1)
            self.assertTrue(dying.claim(1))
            slot = dying.owned[0]
            self.assertTrue((slot/'prelaunch').exists())
            self.assertFalse((slot/'groups-ready').exists())
            dead = subprocess.Popen(['true']); dead.wait()
            (slot/'pid').write_text(str(dead.pid))
            self.assertTrue(module.Slots(1).claim(1))

    def test_dead_owner_with_live_group_is_not_reclaimed(self):
        self.config(1)
        group = subprocess.Popen(['sleep', '30'], start_new_session=True)
        self.addCleanup(lambda: (group.kill(), group.wait()))
        with mock.patch.dict(os.environ, self.env, clear=True):
            dying = module.Slots(1)
            self.assertTrue(dying.claim(1))
            slot = dying.owned[0]
            dying.record_groups([group])
            dying.launched()
            dead = subprocess.Popen(['true']); dead.wait()
            (slot/'pid').write_text(str(dead.pid))
            claimant = module.Slots(1)
            self.assertFalse(claimant.claim(1))
            self.assertEqual(claimant.stuck, [slot.name])
            self.assertTrue(slot.exists())

    def dead_pid(self):
        dead = subprocess.Popen(['true'])
        dead.wait()
        return dead.pid

    def seed_slot(self, *, running=False, groups_ready=True, groups=None, quarantine=False, pid=None):
        self.config(1)
        slot = self.root / '.cache/heavy-gate/slot-1'
        slot.mkdir(parents=True)
        (slot / 'pid').write_text(str(pid if pid is not None else self.dead_pid()))
        (slot / 'groups').write_text(json.dumps(groups if groups is not None else [424242]))
        if groups_ready:
            (slot / 'groups-ready').touch()
        if running:
            (slot / 'running').touch()
        if quarantine:
            (slot / 'quarantine').touch()
        return slot

    def empty_members(self, _pgid):
        return []

    def zombie_members(self, _pgid):
        return [('Z', 'fixture-zombie')]

    def live_members(self, _pgid):
        return [('S', 'fixture-live')]

    def try_reclaim(self, members):
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(module, 'group_members', side_effect=members):
            return module.Slots(1).claim(1)

    def test_dead_owner_running_marker_empty_groups_reclaimed(self):
        slot = self.seed_slot(running=True)
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(module, 'group_members', side_effect=self.empty_members):
            gates = module.Slots(1)
            gates.reclaim()
            self.assertEqual(gates.stuck, [])
        self.assertFalse(slot.exists())

    def test_dead_owner_live_group_held(self):
        slot = self.seed_slot(running=True)
        self.assertFalse(self.try_reclaim(self.live_members))
        self.assertTrue(slot.exists())

    def test_dead_owner_missing_groups_ready_held(self):
        slot = self.seed_slot(groups_ready=False, running=True)
        self.assertFalse(self.try_reclaim(self.empty_members))
        self.assertTrue(slot.exists())

    def test_dead_owner_malformed_ledger_held(self):
        slot = self.seed_slot(running=True)
        (slot / 'groups').write_text('not-json')
        self.assertFalse(self.try_reclaim(self.empty_members))
        self.assertTrue(slot.exists())

    def test_dead_owner_quarantine_marker_held(self):
        slot = self.seed_slot(running=True, quarantine=True)
        self.assertFalse(self.try_reclaim(self.zombie_members))
        self.assertTrue(slot.exists())

    def test_dead_owner_quarantine_only_empty_groups_reclaimed(self):
        slot = self.seed_slot(quarantine=True)
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(module, 'group_members', side_effect=self.empty_members):
            gates = module.Slots(1)
            gates.reclaim()
            self.assertEqual(gates.stuck, [])
        self.assertFalse(slot.exists())

    def test_live_owner_held(self):
        slot = self.seed_slot(running=True, pid=os.getpid())
        self.assertFalse(self.try_reclaim(self.empty_members))
        self.assertTrue(slot.exists())

    def test_killed_gate_with_live_command_stays_held(self):
        self.config(1)
        self.run_gate(['sleep', '30'])
        slot = self.root/'.cache/heavy-gate/slot-1'
        self.wait_for(lambda: (slot/'groups-ready').exists() and not (slot/'prelaunch').exists())
        pgid = json.loads((slot/'groups').read_text())[0]
        self.addCleanup(lambda: os.killpg(pgid, signal.SIGKILL))
        owner = int((slot/'pid').read_text())
        os.kill(owner, signal.SIGKILL)
        self.processes[-1].wait()
        with mock.patch.dict(os.environ, self.env, clear=True):
            self.assertFalse(module.Slots(1).claim(1))
        self.assertTrue(slot.exists())

    def test_marker_publication_failure_rejects_nested_token(self):
        self.config(1)
        real_touch = pathlib.Path.touch
        failures = []
        def touch(path, *args, **kwargs):
            if path.name in ('quarantine', 'groups-ready'):
                failures.append(path.name)
                raise OSError('fixture marker publication failed')
            return real_touch(path, *args, **kwargs)
        args = module.argparse.Namespace(weight=1, head_checks=False,
                                         command=['--', 'sh', '-c', 'exit 7'])
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(pathlib.Path, 'touch', new=touch):
            with self.assertRaises(OSError):
                module.gate(args)
        self.assertTrue(failures)
        paths = list((self.root/'.cache/heavy-gate').glob('slot-*'))
        self.assertEqual(len(paths), 1)
        with mock.patch.dict(os.environ, dict(self.env,
                             HEAVY_GATE_TOKEN=(paths[0]/'token').read_text()), clear=True):
            self.assertFalse(module.holds_slot())

    def test_live_owner_authorized_but_legacy_token_requires_new_claim(self):
        with mock.patch.dict(os.environ, self.env, clear=True):
            slots = module.Slots(2)
            self.assertTrue(slots.claim(1))
            os.environ['HEAVY_GATE_TOKEN'] = slots.token
            self.assertTrue(module.holds_slot())
            legacy = slots.root/'slot-2'
            legacy.mkdir()
            (legacy/'pid').write_text(str(os.getpid()))
            (legacy/'token').write_text('legacy')
            os.environ['HEAVY_GATE_TOKEN'] = 'legacy'
            self.assertFalse(module.holds_slot())
            slots.revoke()

    def test_authorization_revocation_failure_surfaces_without_signalling(self):
        self.config(1)
        real_rename = pathlib.Path.rename
        def rename(path, target):
            if path.name == 'running':
                raise PermissionError('fixture authorization revocation failed')
            return real_rename(path, target)
        args = module.argparse.Namespace(weight=1, head_checks=False,
                                         command=['--', 'sh', '-c', 'exit 7'])
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(pathlib.Path, 'rename', new=rename), \
             mock.patch.object(module.os, 'killpg') as killpg:
            with self.assertRaises(PermissionError):
                module.gate(args)
            killpg.assert_not_called()
            paths = list((self.root/'.cache/heavy-gate').glob('slot-*'))
            self.assertEqual(len(paths), 1)
            with mock.patch.dict(os.environ, dict(self.env,
                             HEAVY_GATE_TOKEN=(paths[0]/'token').read_text()), clear=True):
                self.assertFalse(module.holds_slot(),
                                 'failed rename must not leave old token authorized')
            marker = self.root/'stale-token-command'
            claimant = module.argparse.Namespace(weight=1, head_checks=False,
                                                 command=['--', 'touch', str(marker)])
            with mock.patch.dict(os.environ, self.env, clear=True), \
                 mock.patch.object(module.time, 'sleep', side_effect=module.Interrupted(signal.SIGTERM)):
                with self.assertRaises(module.Interrupted):
                    module.gate(claimant)
            self.assertFalse(marker.exists(), 'stale token must not admit a command')
            dead = subprocess.Popen(['true'])
            dead.wait()
            (paths[0]/'pid').write_text(str(dead.pid))
            with mock.patch.dict(os.environ, self.env, clear=True), \
                 mock.patch.object(module, 'group_members', side_effect=self.empty_members):
                stuck = module.Slots(1)
                stuck.reclaim()
                self.assertEqual(stuck.stuck, [])
            self.assertFalse(paths[0].exists())

    def test_later_cleanup_cannot_forget_failed_publication(self):
        with mock.patch.dict(os.environ, self.env, clear=True):
            slots = module.Slots(1)
            self.assertTrue(slots.claim(1))
            # Model successful authorization revocation before ledger publication.
            (slots.owned[0]/'running').rename(slots.owned[0]/'quarantine')
            first = mock.Mock(pid=987651)
            later = mock.Mock(pid=987652)
            real_write = pathlib.Path.write_text
            def write(path, text, *args, **kwargs):
                if path.name == 'groups':
                    raise OSError('fixture first publication failed')
                return real_write(path, text, *args, **kwargs)
            with mock.patch.object(pathlib.Path, 'write_text', new=write):
                with self.assertRaises(OSError):
                    slots.record_groups([first])
            slots.record_groups([later])
            # The later group is gone; the earlier survivor must still hold capacity.
            def members(pgid):
                return [('S', 'fixture survivor')] if pgid == first.pid else []
            with mock.patch.object(module, 'group_members', side_effect=members):
                slots.release()
                self.assertEqual(len(list(slots.root.glob('slot-*'))), 1)

    def test_child_status_is_logged_before_cleanup(self):
        self.assertEqual(self.cleanup_gate(ProcessLookupError(), [], signal.SIGTERM,
                                          7, check_status=True), 7)

    def test_cleanup_missing_group_preserves_child_status(self):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            with self.subTest(signal=sig):
                self.assertEqual(self.cleanup_gate(ProcessLookupError(), ['S'], sig, 7), 7)

    def test_completed_group_inspection_failure_preserves_status(self):
        for error in (subprocess.CalledProcessError(1, ['ps']),
                      subprocess.TimeoutExpired(['ps'], 3)):
            with self.subTest(error=type(error).__name__):
                self.assertEqual(self.cleanup_gate(PermissionError(1, 'denied'), [],
                                                  signal.SIGTERM, ps_error=error), 0)
                diagnostic = self.cleanup_stderr.getvalue()
                self.assertIn(f'pgid={self.cleanup_pgid}', diagnostic)
                self.assertIn('signal withheld', diagnostic)
                self.assertIn('inspection failed', diagnostic)

    def test_timeout_reports_command_and_releases_all_slots(self):
        self.config()
        self.env['HEAVY_GATE_TIMEOUT_SECONDS'] = '2'
        _, err = self.finish(self.run_gate(['sleep', '4'], weight=2), 124)
        self.assertEqual(err, 'heavy-gate: timed out after 2s: sleep 4\n')
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def test_timeout_stops_spawned_child(self):
        self.config()
        self.env['HEAVY_GATE_TIMEOUT_SECONDS'] = '2'
        pid_file = self.root/'child-pid'
        code = '''import pathlib, signal, subprocess, sys
child = subprocess.Popen(['sleep', '5'])
pathlib.Path(sys.argv[1]).write_text(str(child.pid))
def stop(*args):
    child.wait()
    sys.exit(0)
signal.signal(signal.SIGTERM, stop)
child.wait()
'''
        p = self.run_gate([sys.executable, '-c', code, str(pid_file)])
        self.wait_for(pid_file.exists)
        pid = int(pid_file.read_text())
        self.finish(p, 124)
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def test_timeout_kills_command_ignoring_sigterm(self):
        self.config()
        self.env['HEAVY_GATE_TIMEOUT_SECONDS'] = '2'
        # Finite even before timeout support, so the RED run leaves no job behind.
        command = ['bash', '-c', "trap '' TERM; end=$((SECONDS+8)); while ((SECONDS<end)); do :; done; echo survived"]
        p = self.run_gate(command)
        started = time.monotonic()
        out, _ = self.finish(p, 124)
        self.assertEqual(out, '')
        self.assertLess(time.monotonic()-started, 8)
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def test_fast_command_preserves_output_and_status_with_timeout(self):
        self.config()
        self.env['HEAVY_GATE_TIMEOUT_SECONDS'] = '2'
        out, err = self.finish(self.run_gate(['sh', '-c', 'echo output; echo error >&2; exit 7']), 7)
        self.assertEqual((out, err), ('output\n', 'error\nheavy-gate: child exited with status 7\n'))

    def test_timeout_can_be_disabled(self):
        self.config()
        for value in ('0', 'none'):
            with self.subTest(value=value):
                self.env['HEAVY_GATE_TIMEOUT_SECONDS'] = value
                self.finish(self.run_gate(['sleep', '2.2']))

    def started(self, label):
        return any(e.split()[1:3] == ['start', label] for e in self.events())

    def test_long_job_keeps_last_slot_for_short_job(self):
        self.config(2)
        first = self.job('long1', 1.5, gate_class='long')
        self.wait_for(lambda: self.started('long1'))
        second = self.job('long2', 0.1, gate_class='long')
        short = self.job('short', 0.1)
        self.finish(short)
        self.assertTrue(self.started('short'))
        self.assertFalse(self.started('long2'), self.events())
        self.finish(first)
        self.finish(second)
        self.assertTrue(self.started('long2'))

    def test_without_long_job_admission_is_unchanged(self):
        self.config(2)
        jobs = [self.job(str(i), 0.3, gate_class=c) for i, c in enumerate((None, None, None, None))]
        for p in jobs:
            self.finish(p)
        self.assert_overlap({str(i): 1 for i in range(4)}, 2)

    def test_long_job_weight_is_capped_to_leave_a_slot(self):
        self.config(2)
        long = self.job('long', 1.5, weight=2, gate_class='long')
        self.wait_for(lambda: self.started('long'))
        self.finish(self.job('short', 0.1))
        self.assertEqual(len(list((self.root/'.cache/heavy-gate').glob('slot-*'))), 1)
        self.finish(long)

    def test_measure_runs_without_slots(self):
        self.config(2)
        heavy = self.job('heavy', 0.3, weight=2)
        self.wait_for(lambda: self.started('heavy'))
        out, err = self.finish(self.run_gate(['true'], measure=True))
        self.assertEqual(err, 'heavy-gate: child exited with status 0\n')
        measure_log = self.root / '.orca' / 'logs' / 'heavy-gate-measure.log'
        self.assertTrue(measure_log.exists())
        self.assertIn('duration_s=', measure_log.read_text())
        self.assertEqual(len(list((self.root/'.cache/heavy-gate').glob('slot-*'))), 2)
        self.finish(heavy)

    def test_measure_timeout_stops_child_and_logs(self):
        self.config()
        self.env['HEAVY_GATE_TIMEOUT_SECONDS'] = '0.2'
        pid_file = self.root / 'measure-pid'
        code = '''import os, pathlib, sys, time
pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))
os.close(1)
os.close(2)
time.sleep(30)
'''
        p = self.run_gate([sys.executable, '-c', code, str(pid_file)], measure=True)
        self.wait_for(pid_file.exists)
        pid = int(pid_file.read_text())
        def cleanup_pid():
            with contextlib.suppress(ProcessLookupError):
                os.kill(pid, signal.SIGKILL)
        self.addCleanup(cleanup_pid)
        self.finish(p, 124)
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        measure_log = self.root / '.orca' / 'logs' / 'heavy-gate-measure.log'
        self.assertTrue(measure_log.exists())
        self.assertIn('duration_s=', measure_log.read_text())

    def host_memory(self, mib):
        self.env['HEAVY_GATE_HARDWARE'] = f'12 8 {mib * 1024 * 1024}'

    def memory_files(self):
        return sorted(p.read_text() for p in (self.root/'.cache/heavy-gate').glob('slot-*/memory'))

    def test_declared_memory_over_host_total_never_runs_at_once(self):
        self.host_memory(3000)
        first = self.job('first', memory=2000, hold=True)
        self.wait_for(lambda: self.started('first'))
        second = self.job('second', 0.1, memory=2000)
        time.sleep(0.5)
        self.assertFalse(self.started('second'), 'second job started while first held its memory')
        self.release('first')
        self.finish(first)
        self.finish(second)
        self.assert_overlap({'first': 1, 'second': 1}, 1)

    def test_declared_memory_that_fits_runs_together(self):
        self.host_memory(3000)
        first = self.job('first', 0.5, memory=1000)
        self.wait_for(lambda: self.started('first'))
        second = self.job('second', 0.1, memory=1000)
        self.wait_for(lambda: self.started('second'))
        self.finish(first)
        self.finish(second)

    def test_memory_env_matches_flag_and_flag_wins(self):
        self.host_memory(3000)
        first = self.job('first', env_memory=2000, hold=True)
        self.wait_for(lambda: self.started('first'))
        self.assertEqual(self.memory_files(), ['2000'])
        second = self.job('second', 0.1, env_memory=2000)
        time.sleep(0.5)
        self.assertFalse(self.started('second'))
        self.release('first')
        self.finish(first)
        self.finish(second)
        flagged = self.job('flagged', memory=500, env_memory=2900, hold=True)
        self.wait_for(lambda: self.started('flagged'))
        self.assertEqual(self.memory_files(), ['500'])
        self.release('flagged')
        self.finish(flagged)

    # Command shapes that run playwright: the argv or the bash -c script names it.
    PLAYWRIGHT_SHAPES = {
        'direct': lambda argv: ['sh', '-c', 'exec "$@"', 'playwright', *argv],
        'bunx': lambda argv: ['sh', '-c', 'shift; exec "$@"', 'bunx', 'playwright', *argv],
        'npx': lambda argv: ['sh', '-c', 'shift; exec "$@"', 'npx', 'playwright', *argv],
        'bashc': lambda argv: ['bash', '-c', 'exec "$@" # bunx playwright test', '_', *argv],
    }

    def test_playwright_default_is_declared_and_declared_value_wins(self):
        self.host_memory(15360)
        for name, wrap in self.PLAYWRIGHT_SHAPES.items():
            job = self.job(name, hold=True, wrap=wrap)
            self.wait_for(lambda: self.started(name))
            self.assertEqual(self.memory_files(), ['8192'], name)
            self.release(name)
            self.finish(job)
        declared = self.job('declared', memory=500, hold=True, wrap=self.PLAYWRIGHT_SHAPES['bunx'])
        self.wait_for(lambda: self.started('declared'))
        self.assertEqual(self.memory_files(), ['500'])
        self.release('declared')
        self.finish(declared)
        env_declared = self.job('envdeclared', env_memory=700, hold=True, wrap=self.PLAYWRIGHT_SHAPES['npx'])
        self.wait_for(lambda: self.started('envdeclared'))
        self.assertEqual(self.memory_files(), ['700'])
        self.release('envdeclared')
        self.finish(env_declared)

    def test_other_undeclared_job_still_declares_nothing(self):
        self.host_memory(15360)
        job = self.job('plain', hold=True)
        self.wait_for(lambda: self.started('plain'))
        self.assertEqual(self.memory_files(), [])
        self.release('plain')
        self.finish(job)

    def test_incident_numbers_9216_job_and_playwright_never_run_at_once(self):
        self.host_memory(15360)
        checks = self.job('checks', memory=9216, hold=True)
        self.wait_for(lambda: self.started('checks'))
        browser = self.job('browser', 0.1, wrap=self.PLAYWRIGHT_SHAPES['bunx'])
        time.sleep(0.5)
        self.assertFalse(self.started('browser'), 'browser run started beside a 9216 MiB job')
        self.release('checks')
        self.finish(checks)
        self.finish(browser)
        self.assert_overlap({'checks': 1, 'browser': 1}, 1)

    def test_memory_record_is_in_the_slot_and_released_with_it(self):
        self.host_memory(3000)
        self.config(2)
        heavy = self.job('heavy', 0.5, weight=2, memory=1500)
        self.wait_for(lambda: self.started('heavy'))
        self.assertEqual(self.memory_files(), ['1500'])
        self.finish(heavy)
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def test_dead_owner_does_not_hold_declared_memory(self):
        self.host_memory(3000)
        slot = self.root/'.cache/heavy-gate/slot-1'
        slot.mkdir(parents=True)
        dead = subprocess.Popen(['true']); dead.wait()
        (slot/'pid').write_text(str(dead.pid))
        (slot/'memory').write_text('2500')
        _, err = self.finish(self.job('after', 0.1, memory=2000))
        self.assertTrue(self.started('after'), err)
        self.assertFalse(slot.exists())

    def test_job_larger_than_host_runs_alone_and_does_not_wait_for_ever(self):
        self.host_memory(3000)
        big = self.job('big', memory=5000, hold=True)
        self.wait_for(lambda: self.started('big'))
        small = self.job('small', 0.1, memory=100)
        time.sleep(0.4)
        self.assertFalse(self.started('small'), 'a job larger than the host must run alone')
        self.release('big')
        out, err = self.finish(big)
        self.assertIn('exceeds host memory', err)
        self.assertIn('among jobs that declare memory', err)
        self.finish(small)
        self.assert_overlap({'big': 1, 'small': 1}, 1)

    def test_undeclared_job_is_not_held_by_declared_memory(self):
        self.host_memory(3000)
        declared = self.job('declared', 0.6, memory=3000)
        self.wait_for(lambda: self.started('declared'))
        plain = self.job('plain', 0.1)
        self.wait_for(lambda: self.started('plain'))
        self.finish(plain)
        self.finish(declared)
        self.assertEqual(self.memory_files(), [])

    def test_free_memory_floor_still_blocks_a_declared_job(self):
        self.host_memory(3000)
        self.set_reading('0 10')
        job = self.job('declared', 0.1, memory=100)
        time.sleep(0.4)
        self.assertFalse(self.started('declared'))
        self.set_reading('0 90')
        self.finish(job)

    def test_bad_memory_declaration_is_refused(self):
        for value in ('0', '-5', 'many'):
            _, err = self.finish(self.job(memory=value), 1)
            self.assertIn('memory', err)
        self.assertEqual(self.events(), [])

    def test_memory_floor_blocks_short_job_at_high_load(self):
        self.config(2)
        long = self.job('long', 1.5, gate_class='long')
        self.wait_for(lambda: self.started('long'))
        self.set_reading('13 10')
        short = self.job('short', 0.1)
        time.sleep(0.5)
        self.assertFalse(self.started('short'))
        self.set_reading('0 90')
        self.finish(short)
        self.finish(long)

    def test_long_job_still_waits_on_load_sensor(self):
        self.config(3)
        first = self.job('long1', 1.5, gate_class='long')
        self.wait_for(lambda: self.started('long1'))
        self.set_reading('13 90')
        second = self.job('long2', 0.1, gate_class='long')
        time.sleep(0.5)
        self.assertFalse(self.started('long2'))
        self.set_reading('0 90')
        self.finish(second)
        self.finish(first)

    def test_single_slot_has_nothing_to_reserve(self):
        self.config(1)
        self.finish(self.job('long', 0.1, gate_class='long'))
        self.assertTrue(self.started('long'))

    def test_unknown_class_is_rejected(self):
        self.config(2)
        _, err = self.finish(self.job('x', 0.1, gate_class='lng'), 1)
        self.assertIn('HEAVY_GATE_CLASS', err)
        self.assertFalse(self.started('x'))

    def test_fallback_without_config_respects_two_slots(self):
        jobs = [self.job(str(i), 0.3) for i in range(6)]
        for p in jobs:
            self.finish(p)
        self.assert_overlap({str(i): 1 for i in range(6)}, 2)
        self.assertFalse((self.root/'.config/heavy-gate/slots.conf').exists())

    def test_configured_slots_respected(self):
        self.config(1)
        jobs = [self.job(str(i)) for i in range(3)]
        for p in jobs:
            self.finish(p)
        self.assert_overlap({str(i): 1 for i in range(3)}, 1)

    def assert_config_fallback(self):
        self.set_reading('11 90')
        out, err = self.finish(self.run_gate(['sh', '-c', 'echo ran; exit 7'], weight=2), 7)
        self.assertEqual(out, 'ran\n')
        self.assertEqual(len(err.splitlines()), 2, err)
        self.assertIn('heavy-gate: child exited with status 7\n', err)
        self.assertIn('using slots=2 load_max=12', err)
        _, err = self.finish(self.job(weight=0), 1)
        self.assertIn('weight', err)
        self.set_reading('12.1 90')
        p = self.job(weight=2)
        self.wait_for(lambda: bool(select.select([p.stderr], [], [], 0)[0]))
        warning = p.stderr.readline()
        self.assertIn('using slots=2 load_max=12', warning)
        self.assertIn('load 12.10 exceeds 12', p.stderr.readline())
        self.assertEqual(self.events(), [])
        self.set_reading('11 90')
        _, err = self.finish(p)
        self.assertRegex(err, r'\Aheavy-gate: waited \d+s for admission\nheavy-gate: child exited with status 0\n\Z')
        self.assertEqual(len(self.events()), 2)

    def test_missing_config_warns_and_uses_complete_fallback(self):
        self.assert_config_fallback()

    def test_partial_config_warns_and_uses_complete_fallback(self):
        path = self.config(slots=1, load=1)
        path.write_text(path.read_text().replace('load_max=1\n', ''))
        self.assert_config_fallback()

    def test_non_numeric_slots_warns_and_uses_complete_fallback(self):
        self.config(slots='oops', load=1)
        self.assert_config_fallback()

    def test_zero_slots_warns_and_uses_complete_fallback(self):
        self.config(slots=0, load=1)
        self.assert_config_fallback()

    def test_nan_load_warns_and_uses_complete_fallback(self):
        self.config(slots=1, load='nan')
        self.assert_config_fallback()

    def test_unreadable_config_warns_and_uses_complete_fallback(self):
        path = self.config()
        path.unlink()
        path.mkdir()
        self.assert_config_fallback()

    def test_force_synthetic_calibration_replaces_malformed_config(self):
        path = self.config(slots='oops')
        result = self.probe('--force', '--calibrate', 'true')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(path.read_text(), r'^slots=[123]\nload_max=14\n')
        self.assertEqual(len(result.stderr.splitlines()), 1, result.stderr)

    def test_weight_two_claims_atomically(self):
        self.config(2)
        heavy = self.job('heavy', 0.4, 2)
        self.wait_for(lambda: bool(self.events()))
        light = self.job('light')
        second = self.job('second', weight=2)
        for p in (heavy, light, second):
            self.finish(p)
        self.assert_overlap({'heavy': 2, 'light': 1, 'second': 2}, 2)

    def test_waiting_weight_two_job_gets_a_turn_within_bound(self):
        self.config(2)
        self.env['HEAVY_GATE_MAX_WAIT_SECONDS'] = '0.4'
        weights = {'big': 2}
        first = self.job('l0', 1.0)
        self.wait_for(lambda: self.started('l0'))
        big = self.job('big', 0.1, weight=2)
        lights = [first]
        for i in range(1, 7):
            weights[f'l{i}'] = 1
            lights.append(self.job(f'l{i}', 0.5))
            time.sleep(0.2)
        weights['l0'] = 1
        for p in (big, *lights):
            self.finish(p)
        starts = {e.split()[2]: float(e.split()[0]) for e in self.events() if e.split()[1] == 'start'}
        # Without the bound the light jobs hold a slot until the last one ends.
        self.assertLess(starts['big'], starts['l6'], self.events())
        self.assertLess(starts['big'] - starts['l0'], 0.4 + 1.0 + 0.5, self.events())
        self.assert_overlap(weights, 2)

    def test_weight_one_jobs_run_while_waiter_is_under_bound(self):
        self.config(2)
        self.env['HEAVY_GATE_MAX_WAIT_SECONDS'] = '60'
        first = self.job('l0', 1.2)
        self.wait_for(lambda: self.started('l0'))
        big = self.job('big', 0.1, weight=2)
        time.sleep(0.3)
        self.finish(self.job('l1', 0.1))
        self.assertFalse(self.started('big'), self.events())
        for p in (first, big):
            self.finish(p)
        self.assertTrue(self.started('big'))
        self.assert_overlap({'l0': 1, 'l1': 1, 'big': 2}, 2)

    def test_wait_cap_gives_up_without_running_the_command(self):
        self.config(1)
        self.set_reading('30 90')  # load above the limit: never admitted
        self.env['HEAVY_GATE_WAIT_CAP_SECONDS'] = '0.5'
        _, err = self.finish(self.job(), 75)
        self.assertIn('wait cap of 0.5s reached, not admitted: load 30.00 exceeds', err)
        self.assertEqual(self.events(), [])

    def test_free_memory_floor_is_20_percent(self):
        # #1844: the floor stays at 20% free memory on the host that runs the gate. 19.9 waits, 20.0 runs.
        self.config(1)
        self.set_reading('0 19.9')
        self.env['HEAVY_GATE_WAIT_CAP_SECONDS'] = '0.5'
        _, err = self.finish(self.job('below'), 75)
        self.assertIn('wait cap of 0.5s reached, not admitted: free memory 19.9% is below 20%', err)
        self.assertEqual(self.events(), [])
        self.set_reading('0 20.0')
        self.finish(self.job('at'))
        self.assertTrue(self.started('at'))

    def test_admission_reports_the_wait(self):
        self.config(1)
        self.set_reading('30 90')
        p = self.job()
        time.sleep(1.5)
        self.set_reading('0 90')
        _, err = self.finish(p)
        self.assertRegex(err, r'heavy-gate: waited \d+s for admission')

    def test_bad_wait_cap_is_refused(self):
        self.config(1)
        self.env['HEAVY_GATE_WAIT_CAP_SECONDS'] = 'soon'
        _, err = self.finish(self.job(), 1)
        self.assertIn('wait cap must be', err)

    def test_bad_max_wait_is_refused(self):
        self.config(2)
        self.env['HEAVY_GATE_MAX_WAIT_SECONDS'] = 'soon'
        _, err = self.finish(self.job(), 1)
        self.assertIn('HEAVY_GATE_MAX_WAIT_SECONDS', err)

    def test_weight_above_capacity_takes_every_slot(self):
        self.config(1)
        self.finish(self.job(weight=2))
        self.assertEqual(len(self.events()), 2)

    def test_stale_dead_pid_reclaimed(self):
        self.config(1)
        dead = subprocess.Popen(['true']); dead.wait()
        slot = self.root/'.cache/heavy-gate/slot-1'
        slot.mkdir(parents=True)
        (slot/'pid').write_text(str(dead.pid))
        self.finish(self.job())
        self.assertFalse(slot.exists())

    def test_live_pid_preserved(self):
        self.config(1)
        slot = self.root/'.cache/heavy-gate/slot-1'
        slot.mkdir(parents=True)
        (slot/'pid').write_text(str(os.getpid()))
        p = self.job()
        self.wait_for(lambda: bool(select.select([p.stderr], [], [], 0)[0]))
        self.assertIn('slots', p.stderr.readline())
        self.assertEqual(self.events(), [])
        self.assertEqual((slot/'pid').read_text(), str(os.getpid()))
        import shutil
        shutil.rmtree(slot)
        self.finish(p)

    def test_signal_releases_slots_and_stops_child(self):
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            with self.subTest(signal=sig):
                p = self.job(str(sig), 30, 2)
                self.wait_for(lambda: any(e.split()[2] == str(sig) for e in self.events()))
                pid = int(self.events()[-1].split()[3])
                p.send_signal(sig)
                self.finish(p, 128+sig)
                self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)

    def wait_on_reading(self, reading, expected):
        if not (self.root/'.config/heavy-gate/slots.conf').exists():
            self.config()
        self.set_reading(reading)
        p = self.job()
        self.wait_for(lambda: bool(select.select([p.stderr], [], [], 0)[0]))
        self.assertIn(expected, p.stderr.readline())
        self.assertEqual(self.events(), [])
        self.set_reading('0 90')
        self.finish(p)

    def test_wait_on_high_load_then_resume(self):
        self.wait_on_reading('12.1 90', 'load')

    def test_wait_on_low_memory_then_resume(self):
        self.wait_on_reading('0 19.9', 'free memory')

    def test_configured_load_limit(self):
        self.config(load=3)
        self.wait_on_reading('3.1 90', 'exceeds 3')

    def test_waiter_signal_leaves_no_slots(self):
        self.config()
        self.set_reading('20 90')
        p = self.job()
        self.wait_for(lambda: bool(select.select([p.stderr], [], [], 0)[0]))
        p.terminate()
        self.finish(p, 143)
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def probe(self, *args):
        return subprocess.run(['bash', str(scripts/'hw-probe.sh'), *args], env=self.env,
                              capture_output=True, text=True, timeout=10)

    def test_probe_prints_hardware_without_writing_config(self):
        result = self.probe()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('cores_total=12\ncores_performance=8\nmemory_bytes=1000000000', result.stdout)
        self.assertFalse((self.root/'.config').exists())

    def test_calibration_refuses_high_load_without_starting_command(self):
        for limit in (None, 4):
            with self.subTest(limit=limit):
                if limit:
                    self.config(load=limit)
                self.set_reading('12.1 90')
                result = self.probe('--force', '--calibrate', 'touch '+str(self.root/'ran'))
                self.assertEqual(result.returncode, 1)
                self.assertIn('calibration refused', result.stderr)
                self.assertFalse((self.root/'ran').exists())

    def test_calibration_refuses_while_heavy_job_runs(self):
        p = self.job(delay=0.5)
        self.wait_for(lambda: bool(self.events()))
        result = self.probe('--calibrate', 'true')
        self.assertEqual(result.returncode, 1)
        self.assertIn('heavy jobs are running', result.stderr)
        self.finish(p)

    def test_failed_synthetic_calibration_preserves_config(self):
        path = self.config()
        before = path.read_text()
        result = self.probe('--force', '--calibrate', 'exit 9')
        self.assertEqual(result.returncode, 1)
        self.assertEqual(path.read_text(), before)
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def test_existing_calibration_requires_force(self):
        path = self.config()
        before = path.read_text()
        result = self.probe('--calibrate', 'touch '+str(self.root/'ran'))
        self.assertEqual(result.returncode, 1)
        self.assertIn('--force', result.stderr)
        self.assertEqual(path.read_text(), before)
        self.assertFalse((self.root/'ran').exists())

    def test_calibration_load_limit_uses_total_cores(self):
        self.env['HEAVY_GATE_HARDWARE'] = '10 4 1000000000'
        self.set_reading('8 90')
        result = self.probe('--calibrate', 'true')
        self.assertEqual(result.returncode, 0, result.stderr)
        path = self.root/'.config/heavy-gate/slots.conf'
        self.assertIn('load_max=12\n', path.read_text())
        # The recorded limit must also permit later calibration at idle team load.
        result = self.probe('--force', '--calibrate', 'true')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_calibration_excludes_cold_warmup_from_baseline(self):
        workload = self.root/'workload.py'
        workload.write_text('''import fcntl, pathlib, time
counter = pathlib.Path(__file__).with_name('invocations')
with counter.open('a+') as stream:
    fcntl.flock(stream, fcntl.LOCK_EX)
    stream.seek(0)
    invocation = len(stream.readlines()) + 1
    stream.write('run\\n')
time.sleep(1.5 if invocation == 1 else 0.15 if invocation == 2 else 0.6)
''')
        import shlex
        result = self.probe('--calibrate', shlex.join([sys.executable, str(workload)]))
        self.assertEqual(result.returncode, 0, result.stderr)
        contents = (self.root/'.config/heavy-gate/slots.conf').read_text()
        self.assertTrue(contents.startswith('slots=1\n'), contents)
        self.assertRegex(result.stdout, r'(?m)^warmup wall_seconds=\d+\.\d+$')
        self.assertEqual(result.stdout.count('round copies='), 3)
        self.assertEqual(contents.count('wall_seconds='), 3)
        self.assertEqual((self.root/'invocations').read_text().splitlines(), ['run']*7)

    def test_synthetic_default_workload_persists_readings_and_fingerprint(self):
        local = self.root/'.config/heavy-gate/calibration.conf'
        local.parent.mkdir(parents=True)
        local.write_text('command=printf "run\\n" >> '+str(self.root/'runs')+'\n')
        result = self.probe('--calibrate')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root/'runs').read_text().splitlines(), ['run']*7)
        path = local.with_name('slots.conf')
        contents = path.read_text()
        self.assertRegex(contents, r'^slots=[123]\nload_max=14\n')
        self.assertIn('# date=', contents)
        self.assertIn('# fingerprint=', contents)
        self.assertIn('"hw.model": "fixture"', contents)
        self.assertEqual(contents.count('wall_seconds='), 3)
        self.assertEqual(contents.count('peak_load='), 3)
        self.assertEqual(contents.count('peak_memory_bytes='), 3)
        result = self.probe('--force', '--calibrate', 'true')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotEqual(path.read_text(), contents)

    def test_changed_fingerprint_warns_and_uses_fallback(self):
        path = self.config(1, 1)
        path.write_text(path.read_text().replace('# fingerprint=', '# old='))
        self.set_reading('2 90')
        p = self.job(weight=2)
        _, err = self.finish(p)
        self.assertEqual(err.count('recalibrate'), 1)
        self.assertIn('slots=2 load_max=12', err)

    def test_fingerprint_ignores_kernel_memory_jitter_but_not_ram_change(self):
        # miniu reports about 20 KB less or more memory across reboots (#2403).
        def digest(memory):
            with mock.patch.dict(os.environ, dict(self.env, HEAVY_GATE_HARDWARE=f'12 8 {memory}'), clear=True):
                return module.fingerprint()[0]
        # miniu's real MemTotal, and a value just under a whole MiB and GiB boundary.
        for base in (15775016 * 1024, 16 * 1024 ** 3 - 10 * 1024):
            with self.subTest(base=base):
                self.assertEqual(digest(base), digest(base + 20 * 1024))
                self.assertEqual(digest(base), digest(base - 20 * 1024))
                self.assertNotEqual(digest(base), digest(base + 1024 ** 3))

    def test_calibration_has_exclusive_machine_budget(self):
        self.config()
        command = 'printf "start\\n" >> '+str(self.root/'calibrating')+'; sleep 0.2'
        p = subprocess.Popen(['bash', str(scripts/'hw-probe.sh'), '--force', '--calibrate', command],
                             env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(p)
        self.wait_for(lambda: (self.root/'calibrating').exists())
        job = self.job()
        self.wait_for(lambda: bool(select.select([job.stderr], [], [], 0)[0]))
        self.assertIn('slots', job.stderr.readline())
        self.assertEqual(self.events(), [])
        self.finish(p)
        self.finish(job)

    def nested(self, inner_count):
        # Every inner gate call runs inside the one slot the outer call holds.
        gate = str(scripts/'heavy-gate.sh')
        inner = f'for i in $(seq 1 {inner_count}); do bash {gate} -- sh -c \'echo "n$i slots=$(ls -d "$HOME"/.cache/heavy-gate/slot-* | wc -l | tr -d " ")"\' & done; wait'
        return subprocess.run(['bash', gate, '--', 'bash', '-c', inner], env=self.env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)

    def test_nested_command_stays_in_accounted_ancestor_group(self):
        self.config(slots=1)
        gate = str(scripts/'heavy-gate.sh')
        outer = "import os,subprocess,sys; print('outer',os.getpgrp(),flush=True); subprocess.run(['bash',sys.argv[1],'--',sys.executable,'-c',\"import os; print('inner',os.getpgrp())\"],check=True)"
        out, _ = self.finish(self.run_gate([sys.executable, '-c', outer, gate]))
        groups = dict(line.split() for line in out.splitlines())
        self.assertEqual(groups['outer'], groups['inner'], 'nested session must remain in tracked group')

    def test_nested_survivor_keeps_capacity_after_outer_parent_exits(self):
        self.config(slots=1)
        ready, done = self.root/'nested-ready', self.root/'nested-done'
        gate = str(scripts/'heavy-gate.sh')
        child = "import pathlib,sys,time; pathlib.Path(sys.argv[1]).touch(); time.sleep(1); pathlib.Path(sys.argv[2]).touch()"
        outer = """import pathlib,subprocess,sys,time
subprocess.Popen(['bash',sys.argv[1],'--',sys.executable,'-c',sys.argv[2],sys.argv[3],sys.argv[4]],
                 stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
limit=time.monotonic()+5
while not pathlib.Path(sys.argv[3]).exists():
 if time.monotonic()>limit: raise RuntimeError('nested readiness missing')
 time.sleep(.01)
"""
        self.finish(self.run_gate([sys.executable, '-c', outer, gate, child, str(ready), str(done)]))
        self.assertFalse(done.exists(), 'survivor must still be live when outer gate exits')
        self.assertTrue(list((self.root/'.cache/heavy-gate').glob('slot-*')),
                        'nested survivor must hold ancestor capacity')
        self.wait_for(done.exists)
        self.finish(self.job('after-survivor'))
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def test_live_heavy_job_keeps_its_slot_and_is_not_signalled(self):
        # (a) #2821: a running gated command holds its slot; a second gate is not admitted and the job ends normally.
        self.config(slots=1)
        holder = self.job('holder', hold=True)
        self.wait_for(lambda: self.events())
        self.env['HEAVY_GATE_WAIT_CAP_SECONDS'] = '1'
        self.finish(self.run_gate(['true']), module.WAIT_CAP_STATUS)
        self.release('holder')
        self.finish(holder)
        self.assertEqual([e.split()[1] for e in self.events()], ['start', 'end'])
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])

    def test_leftover_of_finished_command_is_stopped_and_frees_the_slot(self):
        # (b) #2821: a finished command that leaves a TERM-ignoring child behind no longer leaks its slot.
        self.config(slots=1)
        pidfile = self.root/'leftover'
        _, err = self.finish(self.run_gate(['bash', '-c',
            f'(trap "" TERM; exec sleep 300) >/dev/null 2>&1 & echo $! > {pidfile}']))
        leftover = int(pidfile.read_text())
        self.assertIn(f'stopping pids {leftover}', err)
        self.assertNotIn('capacity held', err)
        self.assertEqual(module.identity(leftover), module.GONE)
        self.assertEqual(list((self.root/'.cache/heavy-gate').glob('slot-*')), [])
        self.finish(self.job('after-leftover'))

    def test_uninspectable_dead_owner_slot_is_released_after_the_bound(self):
        # (b) #2821: a slot whose groups cannot be inspected is held, then released once the bound has passed.
        slot = self.seed_slot(quarantine=True)
        def failing(_pgid):
            raise subprocess.CalledProcessError(1, ['ps'])
        self.assertFalse(self.try_reclaim(failing))
        self.assertFalse(self.try_reclaim(failing))
        self.assertTrue(slot.exists())
        now = time.time()
        (slot/'uninspectable-since').write_text(f'{now - 601!r} {now - 1!r}')
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertTrue(self.try_reclaim(failing))
        self.assertIn('released slot-1', err.getvalue())

    def test_uninspectable_clock_restarts_after_a_gap_in_failures(self):
        # A failure long after the last one is not continuous failure: the bound starts again (#2821).
        slot = self.seed_slot(quarantine=True)
        now = time.time()
        (slot/'uninspectable-since').write_text(f'{now - 7200!r} {now - 3600!r}')
        def failing(_pgid):
            raise subprocess.CalledProcessError(1, ['ps'])
        self.assertFalse(self.try_reclaim(failing))
        self.assertTrue(slot.exists())

    def test_live_group_beats_another_groups_failed_inspection(self):
        # One proven-live group holds even when another recorded group cannot be inspected (#2821).
        slot = self.seed_slot(quarantine=True, groups=[424242, 434343])
        self.env['HEAVY_GATE_UNINSPECTABLE_HOLD_SECONDS'] = '0'
        def mixed(pgid):
            if pgid == 434343:
                raise subprocess.CalledProcessError(1, ['ps'])
            return [('S', 'fixture-live')]
        for _ in range(3):
            self.assertFalse(self.try_reclaim(mixed))
        self.assertTrue(slot.exists())

    def test_leftover_with_unreadable_start_time_is_never_signalled(self):
        # stop_leftovers refuses, and signals nothing, when a leftover's identity cannot be read (#2821).
        with mock.patch.object(module, 'group_members', return_value=[('S', '424242 424243 1 501 S node')]), \
             mock.patch.object(module, 'identity', return_value=module.UNKNOWN), \
             mock.patch.object(module.os, 'kill') as kill, \
             mock.patch.object(module.os, 'killpg') as killpg:
            self.assertIn('424243', module.stop_leftovers(424242))
        kill.assert_not_called()
        killpg.assert_not_called()

    def test_live_group_of_dead_owner_is_never_released_by_the_bound(self):
        # (a) #2821: the bound covers only failed inspection; a group proven live keeps its slot.
        slot = self.seed_slot(quarantine=True)
        self.env['HEAVY_GATE_UNINSPECTABLE_HOLD_SECONDS'] = '0'
        for _ in range(3):
            self.assertFalse(self.try_reclaim(self.live_members))
        self.assertTrue(slot.exists())
        self.assertFalse((slot/'uninspectable-since').exists())

    def test_nested_gate_runs_inside_the_held_slot(self):
        self.config(slots=1)
        done = self.nested(1)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('slots=1', done.stdout)

    def test_four_parallel_nested_jobs_finish_with_one_slot(self):
        self.config(slots=1)
        done = self.nested(4)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.count('slots=1'), 4)

    def test_stale_token_does_not_bypass_the_budget(self):
        self.config(slots=1)
        self.env['HEAVY_GATE_TOKEN'] = 'stale'
        holder = self.job(delay=1)
        self.wait_for(lambda: self.events())
        waiting = self.job(label='second')
        self.wait_for(lambda: bool(select.select([waiting.stderr], [], [], 0)[0]))
        self.assertIn('slots', waiting.stderr.readline())
        self.finish(holder)
        self.finish(waiting)

    def test_free_host_does_not_sleep_before_admission(self):
        self.config(1)
        sleeps = []
        args = module.argparse.Namespace(weight=1, head_checks=False, command=['--', 'true'])
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(module.time, 'sleep', side_effect=lambda s: sleeps.append(s)):
            self.assertEqual(module.gate(args), 0)
        self.assertEqual(sleeps, [])

    def test_wait_appends_host_and_seconds_to_wait_log(self):
        self.config(1)
        wait_log = self.root / '.orca' / 'logs' / 'heavy-gate-wait.log'
        wait_log.parent.mkdir(parents=True, exist_ok=True)
        self.env['HEAVY_GATE_WAIT_LOG'] = str(wait_log)
        self.env['HEAVY_GATE_HOST'] = 'fixture-host'
        holder = self.job('hold', hold=True)
        self.wait_for(lambda: self.started('hold'))
        after = self.job('after', 0.05)
        self.wait_for(lambda: bool(select.select([after.stderr], [], [], 0)[0]))
        self.release('hold')
        self.finish(after)
        self.finish(holder)
        body = wait_log.read_text()
        self.assertRegex(body, r'host=fixture-host wait_s=[0-9.]+')

    def test_wait_log_stays_within_line_bound_after_many_appends(self):
        wait_log = self.root / '.orca' / 'logs' / 'heavy-gate-wait.log'
        wait_log.parent.mkdir(parents=True, exist_ok=True)
        bound = 40
        with mock.patch.dict(os.environ, {**self.env, 'HEAVY_GATE_WAIT_LOG': str(wait_log),
                                          'HEAVY_GATE_WAIT_LOG_MAX_LINES': str(bound)}, clear=True):
            for i in range(bound + 60):
                module.log_heavy_gate_wait(0.5 + i * 0.001)
        lines = [ln for ln in wait_log.read_text().splitlines() if ln.strip()]
        self.assertLessEqual(len(lines), bound)
        self.assertGreater(len(lines), 0)

    def test_failed_wait_log_trim_does_not_break_gate(self):
        wait_log = self.root / '.orca' / 'logs' / 'heavy-gate-wait.log'
        wait_log.parent.mkdir(parents=True, exist_ok=True)
        self.env['HEAVY_GATE_WAIT_LOG'] = str(wait_log)
        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(module, 'trim_heavy_gate_wait_log', side_effect=OSError('trim failed')):
            module.log_heavy_gate_wait(1.0)
        self.config(1)
        args = module.argparse.Namespace(weight=1, head_checks=False, command=['--', 'true'])
        with mock.patch.dict(os.environ, self.env, clear=True):
            self.assertEqual(module.gate(args), 0)

    def test_non_utf8_wait_log_does_not_fail_gate(self):
        wait_log = self.root / '.orca' / 'logs' / 'heavy-gate-wait.log'
        wait_log.parent.mkdir(parents=True, exist_ok=True)
        wait_log.write_bytes(b'\xff\xfejunk\n')
        self.env['HEAVY_GATE_WAIT_LOG'] = str(wait_log)
        self.env['HEAVY_GATE_HOST'] = 'fixture-host'
        self.config(1)
        holder = self.job('hold', hold=True)
        self.wait_for(lambda: self.started('hold'))
        waiter = self.job('after', 0.05)
        self.wait_for(lambda: bool(select.select([waiter.stderr], [], [], 0)[0]))
        self.release('hold')
        self.finish(waiter, 0)
        self.finish(holder, 0)
        self.assertRegex(wait_log.read_bytes().decode('utf-8', errors='replace'),
                         r'host=fixture-host wait_s=[0-9.]+')

    def test_concurrent_wait_log_trims_keep_every_fresh_row(self):
        wait_log = self.root / '.orca' / 'logs' / 'heavy-gate-wait.log'
        wait_log.parent.mkdir(parents=True, exist_ok=True)
        bound = 8
        stamp = '2025-06-01T12:00:00Z'
        seed = [f'{stamp} host=fixture-host wait_s=0.{i:03d}' for i in range(24)]
        wait_log.write_text('\n'.join(seed) + '\n')
        worker_env = dict(self.env, HEAVY_GATE_WAIT_LOG=str(wait_log),
                          HEAVY_GATE_WAIT_LOG_MAX_LINES=str(bound),
                          HEAVY_GATE_HOST='fixture-host')
        markers = [1.111, 2.222, 3.333, 4.444, 5.555, 6.666]
        child = '''import importlib.util, json, os, pathlib, sys
scripts = pathlib.Path(sys.argv[1])
marker = float(sys.argv[2])
env = json.loads(sys.argv[3])
spec = importlib.util.spec_from_file_location('heavy_gate', scripts / 'heavy-gate.py')
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
os.environ.update(env)
mod.log_heavy_gate_wait(marker)
'''
        env_json = json.dumps(worker_env)
        processes = []
        try:
            for marker in markers:
                processes.append(subprocess.Popen(
                    [sys.executable, '-c', child, str(scripts), str(marker), env_json],
                    stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True))
            for proc in processes:
                out, err = proc.communicate(timeout=60)
                self.assertEqual(proc.returncode, 0, err)
        finally:
            for proc in processes:
                if proc.poll() is None:
                    proc.kill()
        body = wait_log.read_text(encoding='utf-8', errors='replace')
        for marker in markers:
            self.assertIn(f'wait_s={marker:.3f}', body, body)


class LightOnlyHostTests(unittest.TestCase):
    """#1965: heavy-gate gate on a light_only_hosts host refuses a heavy command with exit 3."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.fleet = pathlib.Path(temp.name)/'fleet.json'

    def run_gate(self, command, hosts, host='Light-Host.local'):
        self.fleet.write_text(json.dumps({} if hosts is None else {'light_only_hosts': hosts}))
        args = module.argparse.Namespace(weight=1, command=['--'] + command, measure=False)
        err = io.StringIO()
        env = {'FLEET_WATCH_CONFIG': str(self.fleet), 'HEAVY_GATE_HOST': host}
        with mock.patch.dict(os.environ, env), contextlib.redirect_stderr(err), \
             mock.patch.object(module, 'measure_gate', return_value=0) as ran:
            args.measure = True  # a command that passes the light-only check goes on to run; stub that run
            code = module.gate(args)
        return code, err.getvalue(), ran.called

    def test_refuses_build_and_playwright_on_a_light_only_host(self):
        for command in (['bun', 'run', 'build'], ['bunx', 'playwright', 'test'], ['bunx', 'tsc', '--noEmit'],
                        ['psql', '-c', 'select 1']):
            code, err, ran = self.run_gate(command, ['light-host'])
            self.assertEqual(code, 3, command)
            self.assertFalse(ran, command)
            self.assertIn('heavy-gate: refused: light-host is a light-only host', err)
            self.assertIn('push and let a heavy host run it', err)

    def test_refuses_simulator_emulator_next_build_and_regression_on_a_light_only_host(self):
        # #2068: a simulator, an emulator, a next build and a regression run are heavy jobs like a build.
        for command in (['xcrun', 'simctl', 'boot', 'ABCD'], ['xcodebuild', 'test'], ['bash', 'bin/build-and-test.sh'],
                        ['emulator', '-avd', 'Pixel_8'], ['/opt/android/emulator/emulator', '@Pixel_8'],
                        ['avdmanager', 'create', 'avd'], ['bunx', 'next', 'build'], ['bash', 'run-regression.sh']):
            code, err, ran = self.run_gate(command, ['light-host'])
            self.assertEqual((code, ran), (3, False), command)

    def test_allows_one_test_file_on_a_light_only_host(self):
        code, err, ran = self.run_gate(['bun', 'test', 'src/one.test.ts'], ['light-host'])
        self.assertEqual((code, ran), (0, True))
        self.assertNotIn('refused', err)

    def test_other_hosts_and_no_key_behave_as_today(self):
        self.assertEqual(self.run_gate(['bun', 'run', 'build'], ['light-host'], host='big-host')[::2], (0, True))
        self.assertEqual(self.run_gate(['bun', 'run', 'build'], None)[::2], (0, True))

    def test_gh_body_with_heavy_text_is_allowed_on_a_light_only_host(self):
        """#2408: heavy command names in --body/--title prose must not trigger light-only refusal."""
        for command in (
            ['gh', 'pr', 'create', '--body', 'ran bunx tsc --noEmit'],
            ['gh', 'issue', 'create', '--body', 'bun run build succeeded'],
            ['gh', 'pr', 'create', '--title', 'tsc result', '--body', 'all good'],
            ['gh', 'pr', 'create', '--body=ran bunx tsc --noEmit'],
            ['gh', 'issue', 'comment', '5', '-b', 'psql select 1 output here'],
        ):
            code, err, ran = self.run_gate(command, ['light-host'])
            self.assertEqual((code, ran), (0, True), command)
            self.assertNotIn('refused', err, command)

    def test_actual_heavy_commands_still_gated_on_light_only_host(self):
        """#2408: actual execution of gated commands is still refused, body fix is not too broad."""
        for command in (
            ['bunx', 'tsc', '--noEmit'],
            ['bun', 'run', 'build'],
        ):
            code, err, ran = self.run_gate(command, ['light-host'])
            self.assertEqual(code, 3, command)
            self.assertFalse(ran, command)


class SimulatorSlotTests(unittest.TestCase):
    """#1970: one shared booted simulator per host; clone runs may overlap. Claims only, nothing waits."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        patched = mock.patch.dict(os.environ, {'HOME': temp.name})
        patched.start()
        self.addCleanup(patched.stop)
        os.environ.pop('HEAVY_GATE_SIMULATOR_CLONE', None)

    def claim(self, kind):
        slots = module.Slots(3)
        self.addCleanup(slots.release)
        return slots.claim(1, simulator=kind), slots

    def done(self, slots):
        """A finished run: its process groups are proven gone, then the slot is released."""
        slots.record_groups([])
        for path in slots.owned:
            (path / 'running').unlink()
        slots.release()

    def test_a_second_non_clone_run_waits_while_one_runs(self):
        for first, second in (('shared', 'shared'), ('clone', 'shared'), ('shared', 'clone')):
            with self.subTest(first=first, second=second):
                ok, holder = self.claim(first)
                self.assertTrue(ok)
                ok, waiter = self.claim(second)
                self.assertFalse(ok)
                self.assertTrue(waiter.simulator_busy)
                # A job that is not a simulator run still gets a slot.
                ok, other = self.claim('')
                self.assertTrue(ok)
                self.done(other)
                self.done(holder)
                ok, waiter = self.claim(second)
                self.assertTrue(ok)
                self.done(waiter)

    def test_two_clone_runs_both_start(self):
        self.assertTrue(self.claim('clone')[0])
        self.assertTrue(self.claim('clone')[0])

    def test_which_commands_are_simulator_runs(self):
        for command in (['bash', 'bin/build-and-test.sh'], ['xcodebuild', '-scheme', 'App', 'test'],
                        ['xcodebuild', 'test-without-building']):
            self.assertEqual(module.simulator_kind(command), 'shared', command)
        for command in (['xcrun', 'simctl', 'boot', 'ABCD'], ['emulator', '-avd', 'Pixel_8'],
                        ['/sdk/emulator/emulator', '-no-window']):
            self.assertEqual(module.simulator_kind(command), 'shared', command)  # #2068
        self.assertEqual(module.simulator_kind(['bunx', 'playwright', 'test', '@scope/pkg']), '')
        self.assertEqual(module.simulator_kind(['xcodebuild', '-scheme', 'App', 'build']), '')
        self.assertEqual(module.simulator_kind(['bun', 'test']), '')
        with mock.patch.dict(os.environ, {'HEAVY_GATE_SIMULATOR_CLONE': '1'}):
            self.assertEqual(module.simulator_kind(['xcodebuild', 'test']), 'clone')

    def test_the_gate_says_why_it_waits(self):
        self.assertTrue(self.claim('shared')[0])
        args = type('Args', (), {'command': ['--', 'bash', 'build-and-test.sh'], 'weight': 1})()
        err = io.StringIO()
        with mock.patch.dict(os.environ, {'HEAVY_GATE_MAX_WAIT_SECONDS': '0', 'FLEET_WATCH_CONFIG': '/nonexistent'}), \
                mock.patch.object(module, 'config', return_value={'slots': 3, 'load_max': 12.0}), \
                mock.patch.object(module, 'sample', return_value=(0.0, 90.0)), \
                mock.patch.object(module, 'max_admission_wait', return_value=0), \
                mock.patch.object(module.time, 'sleep', side_effect=AssertionError('slept')), \
                contextlib.redirect_stderr(err):
            self.assertEqual(module.gate(args), module.WAIT_CAP_STATUS)
        self.assertEqual(err.getvalue().count('waiting for the iOS simulator slot'), 2, err.getvalue())


class ReleaseTests(unittest.TestCase):
    """`release` stops one worker's jobs, checking pid plus start time before every signal (#2476)."""
    config = GateTests.config
    stop = GateTests.stop

    def setUp(self):
        GateTests.setUp(self)
        self.state = self.root/'.cache/heavy-gate'
        self.env['HEAVY_GATE_RELEASE_GRACE_SECONDS'] = '0.5'
        self.gate_env = dict(self.env)
        self.stub = self.root/'bin'
        self.stub.mkdir()
        # ps seam: ps.ctl is "<fail|reuse> <-A|-p> <pid> <N>", applied from the Nth matching call on
        (self.stub/'ps').write_text(f"""#!/usr/bin/env bash
ctl={self.root}/ps.ctl
if [ -f "$ctl" ]; then
  read -r mode kind pid from < "$ctl"
  if [ "$1" = "$kind" ] && {{ [ "$kind" = -A ] || [ "$2" = "$pid" ]; }}; then
    echo x >> {self.root}/ps.count
    if [ "$(wc -l < {self.root}/ps.count)" -ge "$from" ]; then
      [ "$mode" = fail ] && exit 1
      /bin/ps "$@" | sed -E 's/[0-9]{{4}} *$/1999/'
      exit 0
    fi
  fi
fi
exec /bin/ps "$@"
""")
        (self.stub/'xcrun').write_text(f'#!/usr/bin/env bash\necho "$*" >> {self.root}/xcrun.log\n')
        for name in ('ps', 'xcrun'):
            (self.stub/name).chmod(0o755)
        self.env['PATH'] = f'{self.stub}:{os.environ["PATH"]}'

    def ps_stub(self, mode, kind, pid=0, from_call=1):
        (self.root/'ps.ctl').write_text(f'{mode} {kind} {pid} {from_call}\n')

    def wait_until(self, predicate, what='condition'):
        deadline = time.time() + 10
        while time.time() < deadline:
            if predicate():
                return
            time.sleep(0.05)
        self.fail(f'timed out waiting for {what}')

    def read_pid(self, path):
        self.wait_until(lambda: path.exists() and path.read_text().endswith('\n'), path.name)
        return int(path.read_text())

    def alive(self, pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        return True

    def process(self, script, **options):
        p = subprocess.Popen(['bash', '-c', script], **options)
        def cleanup():
            p.kill()
            p.wait()
        self.addCleanup(cleanup)
        return p

    def stubborn(self):
        """A process that ignores TERM."""
        ready = self.root/'stubborn'
        p = self.process(f'trap "" TERM; echo $$ > {ready}; exec sleep 300')
        self.read_pid(ready)
        return p

    def family(self):
        """A parent that dies on TERM and its child that ignores it."""
        ready = self.root/'child'
        parent = self.process(f"""bash -c 'trap "" TERM; echo $$ > {ready}; exec sleep 300' & wait""")
        child = self.read_pid(ready)
        self.addCleanup(lambda: self.alive(child) and os.kill(child, signal.SIGKILL))
        return parent, child

    def record(self, pid, dispatch='dispatch-x'):
        """Write a real job record for pid."""
        start = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'lstart='], env=dict(os.environ, LC_ALL='C'),
                               capture_output=True, text=True, check=True).stdout.strip()
        jobs = self.state/'jobs'
        jobs.mkdir(parents=True, exist_ok=True)
        path = jobs/f'token-{pid}'
        path.write_text(json.dumps({'pid': pid, 'pstart': start, 'token': f'token-{pid}', 'dispatch': dispatch,
                                    'terminal': '', 'command': 'fixture'}))
        return path

    def records(self):
        jobs = self.state/'jobs'
        return [p for p in jobs.glob('*') if not p.name.startswith('.')] if jobs.exists() else []

    def release(self, *flags):
        return subprocess.run([sys.executable, str(scripts/'heavy-gate.py'), 'release',
                               *(flags or ('--dispatch', 'dispatch-x'))],
                              env=self.env, text=True, capture_output=True, timeout=60)

    def gate(self, label, dispatch='', terminal='', measure=False, env=None):
        """Start a real gate whose command writes its pid to pid-<label>."""
        pidfile = self.root/f'pid-{label}'
        env = dict(env or self.gate_env)
        if dispatch:
            env['HEAVY_GATE_DISPATCH_ID'] = dispatch
        if terminal:
            env['ORCA_TERMINAL_HANDLE'] = terminal
        p = subprocess.Popen(['bash', str(scripts/'heavy-gate.sh'), *(['--measure'] if measure else []), '--',
                              'bash', '-c', f'echo $$ > {pidfile}; exec sleep 300'], env=env, text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(p)
        return p, pidfile

    def refused(self, p, pidfile, status):
        _out, err = p.communicate(timeout=20)
        self.assertEqual(p.returncode, status, err)
        self.assertFalse(pidfile.exists(), 'the command ran')
        return err

    def marker(self, key, when):
        (self.state/'released').mkdir(parents=True, exist_ok=True)
        (self.state/'released'/key).write_text(repr(when))

    def read_only(self, name):
        if os.geteuid() == 0:
            self.skipTest('root ignores directory permissions')
        folder = self.state/name
        folder.mkdir(parents=True, exist_ok=True)
        folder.chmod(0o555)
        self.addCleanup(folder.chmod, 0o755)

    def test_gate_pid_reused_before_term_gets_no_signal(self):
        p = self.stubborn()
        record = self.record(p.pid)
        self.ps_stub('reuse', '-p', p.pid)
        done = self.release()
        self.assertEqual((done.returncode, done.stdout), (0, ''), done.stderr)
        self.assertIsNone(p.poll())
        self.assertFalse(record.exists())

    def test_gate_identity_change_between_term_and_kill_is_not_killed(self):
        p = self.stubborn()
        self.record(p.pid)
        self.ps_stub('reuse', '-p', p.pid, 3)  # step 1 and the TERM check see the real start time
        done = self.release()
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIsNone(p.poll(), 'KILL was sent to a pid that changed identity')

    def test_descendant_reused_before_kill_survives(self):
        parent, child = self.family()
        self.record(parent.pid)
        self.ps_stub('reuse', '-p', child)
        done = self.release()
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIsNotNone(parent.poll())
        self.assertTrue(self.alive(child), 'a reused child pid was signalled')

    def test_reparented_descendant_is_still_killed(self):
        parent, child = self.family()
        record = self.record(parent.pid)
        done = self.release()
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn('stopped heavy-gate job', done.stdout)
        self.wait_until(lambda: not self.alive(child), 'the reparented child to die')
        self.assertFalse(record.exists())

    def test_release_never_signals_the_process_group(self):
        leader = self.process('exec sleep 300', preexec_fn=os.setpgrp)
        member = self.process('exec sleep 300', preexec_fn=lambda: os.setpgid(0, leader.pid))
        self.assertEqual(os.getpgid(member.pid), leader.pid)
        self.record(leader.pid)
        done = self.release()
        self.assertIn('stopped heavy-gate job', done.stdout)
        self.assertIsNotNone(leader.poll())
        self.assertIsNone(member.poll(), 'a group member the record does not name was signalled')

    def test_ps_failing_at_the_gate_check_keeps_the_record(self):
        p = self.stubborn()
        record = self.record(p.pid)
        self.ps_stub('fail', '-p', p.pid)
        done = self.release()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('could not stop heavy-gate job', done.stdout)
        self.assertTrue(record.exists())
        self.assertIsNone(p.poll())

    def test_ps_failing_at_the_descendant_snapshot_still_stops_the_gate(self):
        p = self.stubborn()
        self.record(p.pid)
        self.ps_stub('fail', '-A')
        done = self.release()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('could not check the child processes', done.stdout)
        self.assertEqual(p.wait(timeout=10), -signal.SIGKILL)

    def test_ps_failing_at_the_check_before_kill_sends_no_kill(self):
        p = self.stubborn()
        record = self.record(p.pid)
        self.ps_stub('fail', '-p', p.pid, 3)
        done = self.release()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('could not stop heavy-gate job', done.stdout)
        self.assertTrue(record.exists())
        self.assertIsNone(p.poll())

    def test_ps_failing_at_registration_stops_the_gate(self):
        (self.root/'ps.ctl').write_text('')
        (self.stub/'ps').write_text('#!/usr/bin/env bash\nexit 1\n')
        p, pidfile = self.gate('x', dispatch='dispatch-x', env=self.env)
        self.assertIn('cannot read its own process start time', self.refused(p, pidfile, 1))

    def test_release_marker_not_written_still_stops_the_job(self):
        self.config(2)
        gate_x, pidfile = self.gate('x', dispatch='dispatch-x')
        pid = self.read_pid(pidfile)
        self.read_only('released')
        done = self.release()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('release marker was not written', done.stdout)
        self.assertIn('stopped heavy-gate job', done.stdout)
        gate_x.wait(timeout=10)
        self.wait_until(lambda: not self.alive(pid), 'the job to die')

    def test_gate_with_unwritable_released_folder_does_not_run(self):
        self.read_only('released')
        self.refused(*self.gate('x', dispatch='dispatch-x'), 1)

    def test_gate_with_unwritable_jobs_folder_does_not_run(self):
        self.read_only('jobs')
        self.refused(*self.gate('x', dispatch='dispatch-x'), 1)

    def test_unreadable_marker_stops_the_gate(self):
        self.config(2)
        (self.state/'released'/'dispatch-x').mkdir(parents=True)
        self.refused(*self.gate('x', dispatch='dispatch-x'), 76)

    def test_marker_written_after_the_gate_started_stops_it(self):
        self.config(2)
        self.marker('dispatch-x', time.time() + 60)
        self.refused(*self.gate('x', dispatch='dispatch-x'), 76)
        self.assertEqual(self.records(), [])

    def test_measure_gate_released_before_it_starts_does_not_run(self):
        self.config(2)
        self.marker('dispatch-x', time.time() + 60)
        self.refused(*self.gate('m', dispatch='dispatch-x', measure=True), 76)

    def test_gate_with_only_a_terminal_handle_is_released_by_it(self):
        self.config(2)
        gate_x, pidfile = self.gate('x', terminal='term_one')
        pid = self.read_pid(pidfile)
        self.assertEqual(self.release('--terminal', 'term_two').stdout, '')
        self.assertTrue(self.alive(pid))
        self.assertIn('stopped heavy-gate job', self.release('--terminal', 'term_one').stdout)
        gate_x.wait(timeout=10)
        self.wait_until(lambda: not self.alive(pid), 'the job to die')

    def test_gate_started_after_a_release_of_the_same_terminal_runs(self):
        self.config(2)
        self.marker('term_reused', time.time() - 30)
        _gate, pidfile = self.gate('x', terminal='term_reused')
        self.assertTrue(self.alive(self.read_pid(pidfile)))

    def test_ids_that_differ_only_in_unsafe_characters_keep_separate_markers(self):
        self.config(2)
        self.assertEqual(self.release('--terminal', 'worker/a').returncode, 0)
        self.marker('worker_a', 0)
        keys = ['worker/a', 'worker_a', 'worker%2fa', '.', '..', '.a']
        names = [module.marker_path(self.state, key).name for key in keys]
        self.assertEqual(len(set(names)), len(keys), names)
        self.assertFalse([name for name in names if name.startswith('.') or '/' in name], names)
        self.marker('worker_a', time.time() - 30)
        self.assertEqual(self.release('--terminal', 'worker/a').returncode, 0)
        self.assertLess(float((self.state/'released/worker_a').read_text()), time.time() - 20)

    def test_grace_that_is_not_a_bounded_number_cannot_wait_forever(self):
        for value, expected in (('nan', 8), ('inf', 8), ('-inf', 8), ('junk', 8), ('1e9', 60), ('-1', 0), ('0.5', 0.5)):
            with mock.patch.dict(os.environ, {'HEAVY_GATE_RELEASE_GRACE_SECONDS': value}):
                self.assertEqual(module.release_grace(), expected, value)

    def test_release_calls_no_simctl_shutdown(self):
        p = self.stubborn()
        self.record(p.pid)
        self.assertIn('stopped heavy-gate job', self.release().stdout)
        log = self.root/'xcrun.log'
        self.assertNotIn('shutdown', log.read_text() if log.exists() else '')

    def test_release_stops_queued_and_running_jobs_of_one_dispatch_only(self):
        self.config(2)
        gate_y, file_y = self.gate('y', dispatch='dispatch-y')
        pid_y = self.read_pid(file_y)
        running, file_x = self.gate('x', dispatch='dispatch-x')
        pid_x = self.read_pid(file_x)
        queued, queued_file = self.gate('q', dispatch='dispatch-x')
        self.wait_until(lambda: len(self.records()) == 3, 'three records')
        self.assertFalse(queued_file.exists())
        done = self.release()
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn('stopped heavy-gate job', done.stdout)
        # the queued gate is stopped by release, or refuses itself (76) when the freed slot lets it see the marker first
        self.assertNotEqual(running.wait(timeout=10), 0)
        self.assertNotEqual(queued.wait(timeout=10), 0)
        self.wait_until(lambda: not self.alive(pid_x), 'the running job to die')
        self.assertFalse(queued_file.exists())
        self.assertTrue(self.alive(pid_y))
        self.assertIsNone(gate_y.poll())

    def test_measure_job_is_recorded_and_stopped(self):
        self.config(2)
        gate_x, pidfile = self.gate('m', dispatch='dispatch-x', measure=True)
        pid = self.read_pid(pidfile)
        self.assertIn('stopped heavy-gate job', self.release().stdout)
        gate_x.wait(timeout=10)
        self.wait_until(lambda: not self.alive(pid), 'the job to die')

    def test_record_removal_that_raises_still_frees_the_slot(self):
        self.config(1)
        real_register = module.register_job

        def register(started, command):
            job = real_register(started, command)
            job.path = mock.Mock(unlink=mock.Mock(side_effect=PermissionError('cannot remove')))
            return job

        args = module.argparse.Namespace(weight=1, head_checks=False, memory_mb=None, max_wait=None, measure=False,
                                         command=['--', 'true'])
        with mock.patch.dict(os.environ, dict(self.gate_env, HEAVY_GATE_DISPATCH_ID='dispatch-x')), \
                mock.patch.object(module, 'register_job', side_effect=register), \
                contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(module.gate(args), 0)
        again = subprocess.run(['bash', str(scripts/'heavy-gate.sh'), '--', 'true'], env=self.gate_env, text=True,
                               capture_output=True, timeout=20)
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertNotIn('waiting for', again.stderr)

    def test_gate_without_an_identity_records_nothing(self):
        self.config(2)
        done = subprocess.run(['bash', str(scripts/'heavy-gate.sh'), '--', 'true'], env=self.gate_env, text=True,
                              capture_output=True, timeout=30)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.records(), [])

    def test_release_writes_markers_and_deletes_day_old_ones(self):
        self.marker('stale-key', time.time() - 90000)
        before = time.time()
        self.assertEqual(self.release('--dispatch', 'dispatch-x', '--terminal', 'term_x').returncode, 0)
        self.assertGreaterEqual(float((self.state/'released/dispatch-x').read_text()), before)
        self.assertTrue((self.state/'released/term_x').exists())
        self.assertFalse((self.state/'released/stale-key').exists())

    def test_release_with_no_id_is_an_error(self):
        done = subprocess.run([sys.executable, str(scripts/'heavy-gate.py'), 'release'], env=self.env,
                              capture_output=True, timeout=30)
        self.assertNotEqual(done.returncode, 0)

    def test_broken_record_is_reported_and_kept(self):
        (self.state/'jobs').mkdir(parents=True)
        (self.state/'jobs'/'broken').write_text('not json')
        done = self.release()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('could not stop', done.stdout)
        self.assertTrue((self.state/'jobs'/'broken').exists())


class FullSuiteLockTests(unittest.TestCase):
    """#2505: one full test suite per host. A second `bun run test` or `bun test` with no file waits for the first."""
    setUp = GateTests.setUp
    stop = GateTests.stop
    config = GateTests.config
    wait_for = GateTests.wait_for
    events = GateTests.events
    finish = GateTests.finish
    started = GateTests.started

    def bun(self, label, *args, hold=False, nest=False, measure=True):
        bindir = self.root/'bin'
        bindir.mkdir(exist_ok=True)
        fake = bindir/'bun'
        if not fake.exists():
            fake.write_text('''#!/usr/bin/env bash
echo "0 start $BUN_LABEL $$" >>"$BUN_EVENTS"
if [ -n "${BUN_HOLD:-}" ]; then while [ ! -e "$BUN_HOLD" ]; do sleep 0.02; done; fi
if [ -n "${BUN_NEST:-}" ]; then
  BUN_NEST="${BUN_NEST#1}" BUN_HOLD= BUN_LABEL="$BUN_LABEL-inner" bash "$BUN_GATE" -- bun run test || exit 9
fi
echo "0 end $BUN_LABEL $$" >>"$BUN_EVENTS"
''')
            fake.chmod(0o755)
        env = dict(self.env, PATH=f'{bindir}:{os.environ["PATH"]}', BUN_LABEL=label, BUN_EVENTS=str(self.root/'events'),
                   BUN_GATE=str(scripts/'heavy-gate.sh'), BUN_HOLD=str(self.root/f'release-{label}') if hold else '',
                   BUN_NEST='1' * int(nest))
        admission = ['--measure'] if measure else ['--weight', '1']
        p = subprocess.Popen(['bash', str(scripts/'heavy-gate.sh'), *admission, '--', 'bun', *args],
                             env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(p)
        return p

    def release(self, label):
        (self.root/f'release-{label}').write_text('go')

    def test_full_suite_detection(self):
        full = [['bun', 'run', 'test'], ['bun', 'test'], ['bun', 'test', '--parallel'],
                ['bun', 'run', 'test', '--', '--parallel'], ['/opt/bin/bun', 'test', '--timeout', '5000'],
                ['bash', '-c', 'cd app && bun run test'], ['bun', 'test', '-t', 'checkout'],
                ['bun', 'test', '-t', 'checkout flow'], ['bash', '-c', 'cd web && bun run test 2>&1 | tail -20'],
                ['bash', '-c', 'bun test --parallel >/tmp/out.log'], ['bash', '-lc', 'bun run test > /tmp/out.log'],
                ['env', 'CI=1', '/bin/bash', '-c', 'bun test 2>/dev/null'], ['zsh', '-c', 'bun test >>log <in'],
                ['bash', '-euo', 'pipefail', '-c', 'bun run test | tee out'], ['bash', '--login', '-c', 'bun test'],
                ['bash', '-c', 'cd web\nbun run test\necho done'], ['bash', '-c', 'bun run test|tail -20'],
                ['bash', '-c', 'cd web&&bun run test'], ['bun', '--cwd', 'web', 'test'],
                ['bun', 'run', '--cwd', 'web', 'test'], ['env', 'BUN=/opt/homebrew/bin/bun', 'bun', 'run', 'test'],
                ['bash', '-c', 'BUN=/usr/local/bin/bun bun run test'],
                ['bash', '-c', 'bun run test # log\necho done'], ['bash', '-c', 'echo "a # b"\nbun run test'],
                ['bash', '-c', "echo 'x # y'; bun run test"], ['bash', '-c', '# setup\nbun test'],
                ['bash', '--rcfile', './rc', '-c', 'bun run test'], ['bash', '--init-file', './rc', '--norc', '-c', 'bun test']]
        targeted = [['bun', 'test', 'src/a.test.ts'], ['bun', 'test', '--parallel', 'src/lib'],
                    ['bun', 'run', 'test', 'src/a.test.ts'], ['bun', 'run', 'test:e2e'], ['bun', 'run', 'build'],
                    ['bunx', 'playwright', 'test'], ['bash', '-c', 'bun test src/a.test.ts'], ['true'],
                    ['gh', 'pr', 'comment', '--body', 'ran bun run test'], ['echo', 'bun test'],
                    ['bash', '-c', 'bun test src/a.test.ts 2>&1 | tail -20'],
                    ['bash', '-c', 'cd web\nbun test src/a.test.ts'], ['bun', '--cwd', 'web', 'test', 'src/a.test.ts'],
                    ['bash', '-c', '# bun run test\necho done'], ['bash', '-c', 'echo "bun run test # x"'],
                    ['bash', '-c', 'bun test src/a.test.ts # all\necho done']]
        for argv in full:
            self.assertTrue(module.full_suite(argv), argv)
        for argv in targeted:
            self.assertFalse(module.full_suite(argv), argv)

    def test_env_split_and_gtimeout_full_suite_detection(self):
        # #3633: env -S (quoted or unquoted) and gtimeout (with timeout options) count as a full suite.
        full = [
            ['env', '-S', 'bun', 'run', 'test'],
            ['env', '-S', 'bun run test'],
            ['env', '--split-string', 'bun run test'],
            ['env', '-i', '-S', 'FOO=1 bun test --parallel'],
            ['env', '-S', '-u HOME bun run test'],
            ['bash', '-c', 'env -S "bun run test"'],
            ['bash', '-c', 'env -S bun run test'],
            ['gtimeout', '600', 'bun', 'run', 'test'],
            ['/opt/homebrew/bin/gtimeout', '600', 'bun', 'run', 'test'],
            ['gtimeout', '-k', '5', '600', 'bun', 'run', 'test'],
            ['gtimeout', '-k', '5', '-s', 'TERM', '600', 'bun', 'run', 'test'],
            ['gtimeout', '--kill-after', '5', '--signal', 'KILL', '600', 'bun', 'test'],
            ['gtimeout', '-k', '5', '--', '600', 'bun', 'run', 'test'],
            ['gtimeout', '600', 'bash', '-c', 'bun run test'],
            ['gtimeout', '-k', '5', '600', 'env', '-S', 'bun run test'],
            ['env', '-S', 'gtimeout 600 bun run test'],
        ]
        not_full = [
            ['env', '-S', 'echo bun test'],
            ['env', '-S', 'echo', 'bun', 'test'],
            ['env', '-S', 'bun test src/a.test.ts'],
            ['env', '-S', 'bun', 'test', 'src/a.test.ts'],
            ['gtimeout', '600', 'bun', 'test', 'src/a.test.ts'],
            ['gtimeout', '-k', '5', '600', 'bun', 'test', 'src/a.test.ts'],
            ['gtimeout', '600', 'echo', 'bun', 'test'],
            ['gtimeout', '600', 'bash', '-c', 'bun test src/a.test.ts'],
            ['gtimeout', '600'],
            ['env', '-S', "bun 'run test"],
            ['env', '-S', 'bun "run test'],
            ['env', '-S'],
            ['bash', '-c', 'env -S "bun \'run test"'],
        ]
        for argv in full:
            with self.subTest(full=argv):
                self.assertTrue(module.full_suite(argv), argv)
        for argv in not_full:
            with self.subTest(not_full=argv):
                self.assertFalse(module.full_suite(argv), argv)

    def test_bun_counts_only_in_command_position(self):
        # Review FAIL: any `bun` word in a segment matched, so `echo bun test; sleep 600` held the lock for 10 minutes.
        for argv in [['bash', '-c', 'echo bun test; sleep 600'], ['bash', '-c', 'echo bun run test'],
                     ['bash', '-c', 'printf "%s" bun test'], ['bash', '-c', 'grep bun test'],
                     ['env', 'echo', 'bun', 'test'], ['bash', '-c', 'nice -n 5 echo bun test']]:
            self.assertFalse(module.full_suite(argv), argv)
        for argv in [['bash', '-c', 'FOO=1 env BUN=/opt/homebrew/bin/bun bun run test'],
                     ['bash', '-c', 'env -i -u HOME --unset=PATH X=1 bun test'], ['bash', '-c', 'command -p bun test'],
                     ['bash', '-c', 'exec nohup time -p nice -n 5 bun run test'], ['nohup', 'bun', 'test'],
                     ['bash', '-c', "echo $'it\\'s'\ncd web && bun run test"],
                     # Review FAIL: env options that take a value hid the shell from shell_script().
                     ['env', '-u', 'HOME', 'bash', '-c', 'bun run test'], ['env', '-C', '/tmp', 'bash', '-c', 'bun test'],
                     ['env', '--unset', 'HOME', 'bash', '-c', 'bun test'], ['env', '-S', "bash -c 'bun run test'"],
                     ['env', '-i', '-u', 'A', '-C', 'web', 'X=1', 'sh', '-c', 'bun test']]:
            self.assertTrue(module.full_suite(argv), argv)

    def test_heredoc_bodies_are_data_not_commands(self):
        # Review FAIL: a heredoc body line `bun test` took the full suite lock.
        for script in ["cat <<'EOF'\nbun test\nEOF", 'cat <<-EOF\n\tbun run test\n\tEOF', "grep foo <<< 'bun test'",
                       'cat <<A <<"B"\nbun test\nA\nbun run test\nB', 'cat <<\\EOF\nbun test\nEOF',
                       "cat <<EOF\ndon't\nbun test\nEOF"]:
            self.assertFalse(module.full_suite(['bash', '-c', script]), script)
        for script in ["cat <<'EOF'\nhello\nEOF\nbun test", 'cat <<-EOF\n\tx\n\tEOF\nbun run test',
                       'echo "a << b"\nbun test', "cat <<EOF\nbun test\nEOFX\nEOF\nbun test",
                       'echo $((1<<2))\nbun test', '(( x <<= 1 ))\nbun test',
                       # Review FAIL: nested parentheses inside $(( )) ended the shift early.
                       'echo $(( (1 + (2 + 3)) << 1 ))\nbun test']:
            self.assertTrue(module.full_suite(['bash', '-c', script]), script)
        # Review FAIL: a heredoc inside "$( )", and one after $'...' quoting, still exposed its body.
        for script in ['gh pr comment --body "$(cat <<\'EOF\'\nFix quote: "\nbun test\nEOF\n)"',
                       "echo $'it\\'s'\ncat <<EOF\nbun test\nEOF"]:
            self.assertFalse(module.full_suite(['bash', '-c', script]), script)

    def test_full_suite_behind_shell_keywords_or_in_the_fallback_path(self):
        # Review FAIL: `then`/`do`/`{`/`!` hid the command, and the unbalanced quote fallback kept redirections and comments.
        for script in ['if [ -d web ]; then bun run test; fi', 'for d in web; do bun run test; done',
                       '{ bun run test; }', '! bun run test', 'while true; do bun test; break; done',
                       "echo $'it\\'s'\ncd web && bun run test 2>&1 | tail -20",
                       "echo $'it\\'s'\nbun run test >/tmp/out.log", "echo $'it\\'s'\nbun run test # full suite",
                       "echo $'it\\'s'\nbun test > /tmp/out.log"]:
            self.assertTrue(module.full_suite(['bash', '-c', script]), script)
        for script in ['if true; then bun test src/a.test.ts; fi', "echo $'it\\'s'\nbun test src/a.test.ts 2>&1"]:
            self.assertFalse(module.full_suite(['bash', '-c', script]), script)

    def test_echoing_bun_test_takes_no_suite_lock(self):
        self.config(3)
        lock = self.root/'.cache/heavy-gate'/'full-suite.lock'
        for script in ['echo bun test; sleep 0.1', 'echo bun run test']:
            p = subprocess.Popen(['bash', str(scripts/'heavy-gate.sh'), '--weight', '1', '--', 'bash', '-c', script],
                                 env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.processes.append(p)
            self.finish(p)
            self.assertFalse(lock.exists(), script)
        bindir = self.root/'bin'
        bindir.mkdir(exist_ok=True)
        (bindir/'bun').write_text('#!/usr/bin/env bash\necho "${HEAVY_GATE_FULL_SUITE_FD:-none}" >"$BUN_SEEN"\n')
        (bindir/'bun').chmod(0o755)
        env = dict(self.env, PATH=f'{bindir}:{os.environ["PATH"]}', BUN_SEEN=str(self.root/'seen'))
        p = subprocess.Popen(['bash', str(scripts/'heavy-gate.sh'), '--weight', '1', '--', 'bash', '-c',
                              'FOO=1 env BUN=/opt/homebrew/bin/bun bun run test'],
                             env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(p)
        self.finish(p)
        self.assertTrue(lock.exists())
        self.assertNotEqual((self.root/'seen').read_text().strip(), 'none')

    def test_second_full_suite_waits_for_the_first(self):
        self.config(3)
        first = self.bun('first', 'run', 'test', hold=True)
        self.wait_for(lambda: self.started('first'))
        second = self.bun('second', 'test', '--parallel', measure=False)
        time.sleep(0.6)
        self.assertFalse(self.started('second'), self.events())
        self.release('first')
        self.finish(first)
        _, err = self.finish(second)
        self.assertIn('full test suite', err)
        lines = [e.split()[1:3] for e in self.events()]
        self.assertLess(lines.index(['end', 'first']), lines.index(['start', 'second']))

    def test_targeted_file_runs_while_a_full_suite_holds_the_lock(self):
        self.config(3)
        full = self.bun('full', 'run', 'test', hold=True)
        self.wait_for(lambda: self.started('full'))
        self.finish(self.bun('file', 'test', 'src/a.test.ts'))
        self.assertFalse(any(e.split()[1:3] == ['end', 'full'] for e in self.events()))
        self.release('full')
        self.finish(full)

    def test_a_dead_owner_record_does_not_block(self):
        self.config(3)
        root = self.root/'.cache/heavy-gate'
        root.mkdir(parents=True, exist_ok=True)
        (root/'full-suite.lock').write_text('999999\n')
        self.finish(self.bun('after-dead', 'run', 'test'))
        self.assertTrue(self.started('after-dead'))

    def test_the_lock_stays_held_while_the_suite_outlives_its_gate(self):
        self.config(3)
        first = self.bun('first', 'run', 'test', hold=True)
        self.wait_for(lambda: self.started('first'))
        os.kill(first.pid, signal.SIGKILL)
        first.wait(timeout=8)  # its pipes stay open in the surviving suite
        second = self.bun('second', 'run', 'test')
        time.sleep(0.6)
        self.assertFalse(self.started('second'), self.events())
        self.release('first')
        self.finish(second)
        lines = [e.split()[1:3] for e in self.events()]
        self.assertLess(lines.index(['end', 'first']), lines.index(['start', 'second']))

    def test_a_slot_holder_running_a_nested_full_suite_does_not_deadlock(self):
        # Review FAIL: the suite lock was taken before slot admission, so a full suite waiting for the only slot
        # held the lock that the slot holder's nested full suite needed.
        self.config(1)
        verify = self.root/'verify.sh'
        verify.write_text('while [ ! -e "$BUN_HOLD" ]; do sleep 0.02; done\n'
                          'BUN_HOLD= BUN_LABEL=nested bash "$BUN_GATE" -- bun run test\n')
        env = dict(self.env, PATH=f'{self.root/"bin"}:{os.environ["PATH"]}', BUN_EVENTS=str(self.root/'events'),
                   BUN_GATE=str(scripts/'heavy-gate.sh'), BUN_HOLD=str(self.root/'release-outer'), BUN_LABEL='x')
        self.finish(self.bun('warm', 'test', 'src/a.test.ts'))  # writes the fake bun
        outer = subprocess.Popen(['bash', str(scripts/'heavy-gate.sh'), '--weight', '1', '--', 'bash', str(verify)],
                                 env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(outer)
        time.sleep(0.6)
        waiting = self.bun('waiting', 'run', 'test', measure=False)
        time.sleep(0.6)
        self.release('outer')
        self.finish(outer)
        self.assertTrue(self.started('nested'), self.events())
        self.finish(waiting)
        self.assertTrue(self.started('waiting'))

    def test_a_comment_before_a_newline_does_not_hide_the_full_suite(self):
        # Review FAIL: shlex swallowed the newline after `# log`, so `echo done` became a test file argument.
        self.config(3)
        first = self.bun('first', 'run', 'test', hold=True)
        self.wait_for(lambda: self.started('first'))
        second = subprocess.Popen(['bash', str(scripts/'heavy-gate.sh'), '--measure', '--', 'bash', '-c',
                                   'BUN_LABEL=second bun run test # log\necho done'],
                                  env=dict(self.env, PATH=f'{self.root/"bin"}:{os.environ["PATH"]}',
                                           BUN_EVENTS=str(self.root/'events'), BUN_HOLD='', BUN_NEST=''),
                                  text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(second)
        time.sleep(0.6)
        self.assertFalse(self.started('second'), self.events())
        self.release('first')
        self.finish(first)
        self.finish(second)
        lines = [e.split()[1:3] for e in self.events()]
        self.assertLess(lines.index(['end', 'first']), lines.index(['start', 'second']))

    def test_a_nested_full_suite_under_a_killed_gate_does_not_deadlock(self):
        # Review FAIL: the outer gate pid was SIGKILLed while its suite lived on holding the inherited lock fd,
        # so the suite's nested full suite gate waited forever on its own ancestor's lock.
        self.config(3)
        outer = self.bun('outer', 'run', 'test', hold=True, nest=2)
        self.wait_for(lambda: self.started('outer'))
        os.kill(outer.pid, signal.SIGKILL)
        outer.wait(timeout=8)
        other = self.bun('other', 'run', 'test')
        time.sleep(0.6)
        self.assertFalse(self.started('other'), self.events())
        self.release('outer')
        self.wait_for(lambda: any(e.split()[1:3] == ['end', 'outer'] for e in self.events()))
        self.assertTrue(self.started('outer-inner-inner'), self.events())
        self.finish(other)
        lines = [e.split()[1:3] for e in self.events()]
        self.assertLess(lines.index(['end', 'outer']), lines.index(['start', 'other']))

    def test_a_nested_full_suite_does_not_wait_on_its_own_parent(self):
        self.config(3)
        self.finish(self.bun('outer', 'run', 'test', nest=True))
        self.assertTrue(self.started('outer-inner'))


class CalibrationMathTests(unittest.TestCase):
    def readings(self, walls=(10, 14, 16), memory=(30, 60, 70)):
        return [dict(copies=n, wall_seconds=w, peak_memory_percent=m)
                for n, w, m in zip((1, 2, 3), walls, memory)]

    def test_wall_time_limits_slots(self):
        self.assertEqual(module.choose_slots(self.readings()), 2)

    def test_memory_limits_slots(self):
        self.assertEqual(module.choose_slots(self.readings((10, 12, 14), (30, 60, 81))), 2)

    def test_largest_qualifying_round(self):
        self.assertEqual(module.choose_slots(self.readings((10, 12, 14))), 3)

    def test_exact_thresholds_are_excluded(self):
        self.assertEqual(module.choose_slots(self.readings((10, 15, 14), (30, 60, 80))), 1)

    def test_no_safe_round_preserves_existing_settings(self):
        with self.assertRaises(ValueError):
            module.choose_slots(self.readings(memory=(90, 90, 90)))


class BunTestParallelCapTests(unittest.TestCase):
    """#3285: cap `bun test` / `bun run test` parallelism to 3 normally and 1 when the host is heavy."""
    setUp = GateTests.setUp
    stop = GateTests.stop
    config = GateTests.config
    set_reading = GateTests.set_reading
    run_gate = GateTests.run_gate
    job = GateTests.job
    release = GateTests.release
    wait_for = GateTests.wait_for
    events = GateTests.events
    started = GateTests.started
    finish = GateTests.finish

    def fake_bun(self):
        bindir = self.root / 'bin'
        bindir.mkdir(exist_ok=True)
        seen = self.root / 'bun-argv.json'
        seen.unlink(missing_ok=True)
        fake = bindir / 'bun'
        fake.write_text(f'''#!{sys.executable}
import json, pathlib, sys
pathlib.Path({str(seen)!r}).write_text(json.dumps(sys.argv[1:]))
''')
        fake.chmod(0o755)
        return bindir, seen

    def run_bun_gate(self, command, *, measure=False):
        bindir, seen = self.fake_bun()
        env = dict(self.env, PATH=f'{bindir}:{os.environ["PATH"]}')
        admission = ['--measure'] if measure else ['--weight', '1']
        proc = subprocess.Popen(['bash', str(scripts / 'heavy-gate.sh'), *admission, '--', *command],
                                env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(proc)
        _, self.last_stderr = self.finish(proc)
        return json.loads(seen.read_text())

    def test_parallel_cap_from_sensors(self):
        self.assertEqual(module.bun_test_parallel_cap(0.0, 90.0, 0), 3)
        self.assertEqual(module.bun_test_parallel_cap(0.69, 35.0, 0), 3)
        self.assertEqual(module.bun_test_parallel_cap(0.7, 90.0, 0), 1)
        self.assertEqual(module.bun_test_parallel_cap(1.2, 90.0, 0), 1)
        self.assertEqual(module.bun_test_parallel_cap(0.1, 34.9, 0), 1)
        self.assertEqual(module.bun_test_parallel_cap(0.1, 20.0, 0), 1)
        self.assertEqual(module.bun_test_parallel_cap(0.1, 90.0, 1), 1)
        self.assertEqual(module.bun_test_parallel_cap(float('nan'), 90.0, 0), 1)
        self.assertEqual(module.bun_test_parallel_cap(0.1, float('inf'), 0), 1)
        with mock.patch.dict(os.environ, self.env, clear=True):
            self.assertEqual(module.bun_test_parallel_cap(), 3)
            self.set_reading('8.4 90')
            self.assertEqual(module.bun_test_parallel_cap(), 1)
            self.set_reading('0 34')
            self.assertEqual(module.bun_test_parallel_cap(), 1)
            self.set_reading('0 90')
            slot = self.root / '.cache/heavy-gate/slot-1'
            slot.mkdir(parents=True)
            (slot / 'pid').write_text(str(os.getpid()))
            (slot / 'token').write_text('other-token')
            self.assertEqual(module.bun_test_parallel_cap(), 1)
            self.assertEqual(module.bun_test_parallel_cap(exclude_token='other-token'), 3)
            dead = subprocess.Popen(['true'])
            dead.wait()
            (slot / 'pid').write_text(str(dead.pid))
            self.assertEqual(module.bun_test_parallel_cap(), 3)
            waiting = self.root / '.cache/heavy-gate/waiting'
            waiting.mkdir(parents=True)
            (waiting / 'waiter-1').write_text(json.dumps({'pid': os.getpid(), 'weight': 1, 'since': time.time()}))
            self.assertEqual(module.bun_test_parallel_cap(), 1)
            self.assertEqual(module.bun_test_parallel_cap(exclude_token='waiter-1'), 3)
            (waiting / 'waiter-1').write_text(json.dumps({'pid': dead.pid, 'weight': 1, 'since': time.time()}))
            self.assertEqual(module.bun_test_parallel_cap(), 3)
            with mock.patch.object(module, 'sample', side_effect=OSError('sensor failed')):
                self.assertEqual(module.bun_test_parallel_cap(), 1)

    def test_cap_bun_test_command_injects_clamps_and_preserves_lower(self):
        cases = [
            (['bun', 'test'], 3, ['bun', 'test', '--parallel=3']),
            (['bun', 'test'], 1, ['bun', 'test', '--parallel=1']),
            (['/opt/homebrew/bin/bun', 'test', 'src/a.test.ts'], 3,
             ['/opt/homebrew/bin/bun', 'test', '--parallel=3', 'src/a.test.ts']),
            (['bun', 'test', '--', 'src/a.test.ts'], 3, ['bun', 'test', '--parallel=3', '--', 'src/a.test.ts']),
            (['bun', '--cwd', 'web', 'test'], 3, ['bun', '--cwd', 'web', 'test', '--parallel=3']),
            (['env', 'CI=1', 'bun', 'test', '--parallel'], 3, ['env', 'CI=1', 'bun', 'test', '--parallel=3']),
            (['bun', 'test', '--parallel'], 1, ['bun', 'test', '--parallel=1']),
            (['bun', 'test', '--parallel=8'], 3, ['bun', 'test', '--parallel=3']),
            (['bun', 'test', '--parallel=8'], 1, ['bun', 'test', '--parallel=1']),
            (['bun', 'test', '--parallel=2'], 3, ['bun', 'test', '--parallel=2']),
            (['bun', 'test', '--parallel=1'], 3, ['bun', 'test', '--parallel=1']),
            (['bun', 'test', '--parallel=2'], 1, ['bun', 'test', '--parallel=1']),
            (['bun', 'test', '--parallel=8', '--parallel=2'], 3, ['bun', 'test', '--parallel=3', '--parallel=2']),
            (['bun', 'test', '-t', '--parallel'], 3, ['bun', 'test', '--parallel=3', '-t', '--parallel']),
            (['bun', 'run', 'test'], 3, ['bun', 'run', 'test', '--parallel=3']),
            (['bun', 'run', 'test'], 1, ['bun', 'run', 'test', '--parallel=1']),
            (['bun', 'run', '--cwd', 'web', 'test'], 3, ['bun', 'run', '--cwd', 'web', 'test', '--parallel=3']),
            (['bun', 'run', 'test', '--', '-t', 'checkout'], 3,
             ['bun', 'run', 'test', '--', '--parallel=3', '-t', 'checkout']),
            (['bun', 'run', 'test', '--', '--parallel=8'], 3, ['bun', 'run', 'test', '--', '--parallel=3']),
            (['bun', 'run', 'test', '--', '--parallel=2'], 3, ['bun', 'run', 'test', '--', '--parallel=2']),
            (['bun', 'run', 'test', '--', '--parallel=2'], 1, ['bun', 'run', 'test', '--', '--parallel=1']),
            (['bash', '-c', 'cd web && bun run test 2>&1 | tail -20'], 3,
             ['bash', '-c', 'cd web && bun run test --parallel=3 2>&1 | tail -20']),
            (['bash', '-c', 'bun test --parallel=8'], 1, ['bash', '-c', 'bun test --parallel=1']),
            (['bash', '-c', 'bun test --parallel=2'], 3, ['bash', '-c', 'bun test --parallel=2']),
            (['bash', '-c', 'bun test --parallel=2'], 1, ['bash', '-c', 'bun test --parallel=1']),
            (['bash', '-c', 'bun test &>/tmp/out --parallel=8'], 3,
             ['bash', '-c', 'bun test &>/tmp/out --parallel=3']),
            (['bash', '-c', 'cd web && \\\n  bun test --parallel'], 3,
             ['bash', '-c', 'cd web && \\\n  bun test --parallel=3']),
            (['bash', '-c', 'FOO=1 \\\n  bun test'], 1,
             ['bash', '-c', 'FOO=1 \\\n  bun test --parallel=1']),
            (['bash', '-c', 'bun test --parallel=$(sysctl -n hw.ncpu)'], 1,
             ['bash', '-c', 'bun test --parallel=1']),
            (['bash', '-c', 'bun test --parallel=$N'], 3,
             ['bash', '-c', 'bun test --parallel=3']),
            (['bash', '-c', 'bun test --parallel="$N"'], 1,
             ['bash', '-c', 'bun test --parallel=1']),
            (['bash', '-c', 'bun test --parallel=`nproc`'], 3,
             ['bash', '-c', 'bun test --parallel=3']),
            (['bash', '-c', 'out=$(bun test --parallel 2>&1); echo "$out"'], 1,
             ['bash', '-c', 'out=$(bun test --parallel=1 2>&1); echo "$out"']),
            (['bash', '-c', 'out=$(cd web && bun run test)'], 3,
             ['bash', '-c', 'out=$(cd web && bun run test --parallel=3)']),
            (['bash', '-c', 'out=`bun test --parallel`'], 3,
             ['bash', '-c', 'out=`bun test --parallel=3`']),
            (['bash', '-c', 'x=$(echo $(bun test --parallel))'], 1,
             ['bash', '-c', 'x=$(echo $(bun test --parallel=1))']),
            (['env', '-S', "bash -c 'bun run test'"], 3,
             ['env', '-S', "bash -c 'bun run test --parallel=3'"]),
            (['env', '-i', '-S', 'bun test --parallel'], 1,
             ['env', '-i', '-S', 'bun test --parallel=1']),
            (['timeout', '600', 'bun', 'test', '--parallel'], 3,
             ['timeout', '600', 'bun', 'test', '--parallel=3']),
            (['timeout', '-k', '5', '-s', 'TERM', '600', 'bun', 'run', 'test'], 1,
             ['timeout', '-k', '5', '-s', 'TERM', '600', 'bun', 'run', 'test', '--parallel=1']),
            (['gtimeout', '600', 'bun', 'run', 'test'], 3,
             ['gtimeout', '600', 'bun', 'run', 'test', '--parallel=3']),
            (['gtimeout', '-k', '5', '600', 'bun', 'test', '--parallel'], 1,
             ['gtimeout', '-k', '5', '600', 'bun', 'test', '--parallel=1']),
            (['gtimeout', '600', 'bash', '-c', 'bun run test'], 3,
             ['gtimeout', '600', 'bash', '-c', 'bun run test --parallel=3']),
            (['timeout', '600', 'bash', '-c', 'bun run test'], 3,
             ['timeout', '600', 'bash', '-c', 'bun run test --parallel=3']),
            (['timeout', '600', 'bash', '-c', 'bun test --parallel=8'], 1,
             ['timeout', '600', 'bash', '-c', 'bun test --parallel=1']),
            (['timeout', '-k', '5', '-s', 'TERM', '600', 'bash', '-c', 'cd web && bun run test'], 3,
             ['timeout', '-k', '5', '-s', 'TERM', '600', 'bash', '-c', 'cd web && bun run test --parallel=3']),
            (['nice', 'bash', '-c', 'bun run test'], 3,
             ['nice', 'bash', '-c', 'bun run test --parallel=3']),
            (['nice', '-n', '5', 'bash', '-c', 'bun test --parallel'], 1,
             ['nice', '-n', '5', 'bash', '-c', 'bun test --parallel=1']),
            (['timeout', '600', 'nice', '-n', '5', 'env', 'CI=1', 'bash', '-c', 'bun run test'], 3,
             ['timeout', '600', 'nice', '-n', '5', 'env', 'CI=1', 'bash', '-c', 'bun run test --parallel=3']),
            (['timeout', '600', 'env', '-S', "bash -c 'bun run test'"], 3,
             ['timeout', '600', 'env', '-S', "bash -c 'bun run test --parallel=3'"]),
            (['bun', 'run', '--', 'test'], 3, ['bun', 'run', '--', 'test', '--parallel=3']),
            (['bun', '--', 'test'], 3, ['bun', '--', 'test', '--parallel=3']),
            (['bash', '-c', "cat <<'EOF'\nbun test\nEOF\nbun run test"], 3,
             ['bash', '-c', "cat <<'EOF'\nbun test\nEOF\nbun run test --parallel=3"]),
        ]
        for argv, cap, expected in cases:
            with self.subTest(argv=argv, cap=cap):
                self.assertEqual(module.cap_bun_test_command(argv, cap=cap), expected)
        self.assertTrue(module.full_suite(['bun', 'run', '--', 'test']))
        self.assertTrue(module.full_suite(['timeout', '600', 'bun', 'test', '--parallel']))
        self.assertTrue(module.full_suite(['timeout', '600', 'bash', '-c', 'bun run test']))
        self.assertTrue(module.full_suite(['nice', 'bash', '-c', 'bun run test']))
        self.assertTrue(module.full_suite(['nice', '-n', '5', 'bash', '-c', 'bun test']))
        self.assertTrue(module.full_suite(['timeout', '600', 'env', '-S', "bash -c 'bun run test'"]))
        self.assertFalse(module.full_suite(['timeout', '600', 'bash', '-c', 'echo bun test']))
        self.assertFalse(module.full_suite(['nice', '-n', '5', 'bash', '-c', 'bun test src/a.test.ts']))

    def test_non_test_bun_commands_pass_through_unchanged(self):
        untouched = [
            ['bun', 'run', 'build'],
            ['bun', 'run', 'lint'],
            ['bun', 'run', 'test:e2e'],
            ['bun', 'install', '--frozen-lockfile'],
            ['bun', 'x', 'playwright', 'test'],
            ['bunx', 'playwright', 'test'],
            ['bun', 'src/index.ts'],
            ['bun', '--version'],
            ['echo', 'bun', 'test'],
            ['env', '-S', 'echo bun test'],
            ['timeout', '600', 'echo', 'bun', 'test'],
            ['gtimeout', '600', 'echo', 'bun', 'test'],
            ['env', '-S', 'bun "run test'],
            ['timeout', '600', 'bash', '-c', 'bun run build'],
            ['timeout', '600', 'bash', '-c', 'echo bun test'],
            ['nice', 'bash', '-c', 'bun run lint'],
            ['nice', '-n', '5', 'bash', '-c', 'echo bun run test'],
            ['timeout', '600', 'nice', '-n', '5', 'bash', '-c', 'true'],
            ['timeout', '600', 'bash', '--', '-c', 'bun test'],
            ['bash', '-c', 'bun run build && echo bun test'],
            ['bash', '-c', '# bun test\necho done'],
            ['bash', '-c', "cat <<'EOF'\nbun test\nEOF"],
            ['bash', '-c', 'gh pr comment --body "$(cat <<\'EOF\'\nFix quote: "\nbun test\nEOF\n)"'],
        ]
        with mock.patch.object(module, 'sample', side_effect=AssertionError('sensor sampled for non-test command')):
            for argv in untouched:
                with self.subTest(argv=argv):
                    self.assertEqual(module.cap_bun_test_command(argv), argv)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            unparseable = ['bash', '-c', "echo 'unclosed && bun test"]
            self.assertEqual(module.cap_bun_test_command(unparseable), unparseable)
        self.assertIn('could not parse shell script', err.getvalue())

    def test_gate_wraps_bun_test_for_idle_heavy_and_negative_paths(self):
        self.config(2)
        self.assertEqual(self.run_bun_gate(['bun', 'test']), ['test', '--parallel=3'])
        self.assertEqual(self.run_bun_gate(['bun', 'run', 'test']), ['run', 'test', '--parallel=3'])
        self.assertEqual(self.run_bun_gate(['bun', 'test', '--parallel=2']), ['test', '--parallel=2'])
        self.assertEqual(self.run_bun_gate(['bun', 'test', '--parallel=8']), ['test', '--parallel=3'])
        self.assertEqual(self.run_bun_gate(['bun', 'test', '--parallel']), ['test', '--parallel=3'])
        self.assertEqual(self.run_bun_gate(['bash', '-c', 'bun test --parallel']), ['test', '--parallel=3'])
        self.assertEqual(self.run_bun_gate(['bun', 'run', 'build']), ['run', 'build'])
        self.assertEqual(self.run_bun_gate(['bun', 'run', 'test:e2e']), ['run', 'test:e2e'])

        # Heavy by high load per core (9 / 12 = 0.75 >= 0.7, still under load_max=12).
        self.set_reading('9 90')
        self.assertEqual(self.run_bun_gate(['bun', 'test']), ['test', '--parallel=1'])
        self.assertIn('heavy-gate: bun test --parallel=1 (load/core 0.75 >= 0.7)', self.last_stderr)
        self.assertEqual(self.run_bun_gate(['bun', 'test', '--parallel=2']), ['test', '--parallel=1'])
        self.assertEqual(self.run_bun_gate(['bash', '-c', 'bun run test']), ['run', 'test', '--parallel=1'])
        self.assertEqual(self.run_bun_gate(['bash', '-c', 'out=$(bun test --parallel); true']), ['test', '--parallel=1'])

        # Heavy by low free memory (30% < 35%, still above 20% admission floor).
        self.set_reading('0 30')
        self.assertEqual(self.run_bun_gate(['bun', 'test', '--parallel=6']), ['test', '--parallel=1'])
        self.assertIn('heavy-gate: bun test --parallel=1 (free memory 30.0% < 35%)', self.last_stderr)
        self.assertEqual(self.run_bun_gate(['bun', 'run', 'build']), ['run', 'build'])
        self.assertNotIn('--parallel=', self.last_stderr)

        # Heavy by active heavy-gate slot contention (another job holds slot 1).
        self.set_reading('0 90')
        holder = self.job('holder', hold=True)
        self.wait_for(lambda: self.started('holder'))
        try:
            self.assertEqual(self.run_bun_gate(['bun', 'test']), ['test', '--parallel=1'])
            self.assertIn('heavy-gate: bun test --parallel=1 (active heavy-gate contention)', self.last_stderr)
            self.assertEqual(self.run_bun_gate(['bun', 'test'], measure=True), ['test', '--parallel=1'])
        finally:
            self.release('holder')
            self.finish(holder)
        self.assertEqual(self.run_bun_gate(['bun', 'test'], measure=True), ['test', '--parallel=3'])


class XcodebuildParallelCapTests(unittest.TestCase):
    """#3286: enforce `-parallel-testing-enabled NO` on `xcodebuild` `test` / `test-without-building`."""
    setUp = GateTests.setUp
    stop = GateTests.stop
    config = GateTests.config
    finish = GateTests.finish

    def fake_xcodebuild(self):
        bindir = self.root / 'bin'
        bindir.mkdir(exist_ok=True)
        seen = self.root / 'xcodebuild-argv.json'
        seen.unlink(missing_ok=True)
        fake = bindir / 'xcodebuild'
        fake.write_text(f'''#!{sys.executable}
import json, pathlib, sys
pathlib.Path({str(seen)!r}).write_text(json.dumps(sys.argv[1:]))
''')
        fake.chmod(0o755)
        return bindir, seen

    def run_xcode_gate(self, command, *, measure=False):
        bindir, seen = self.fake_xcodebuild()
        env = dict(self.env, PATH=f'{bindir}:{os.environ["PATH"]}')
        admission = ['--measure'] if measure else ['--weight', '1']
        proc = subprocess.Popen(['bash', str(scripts / 'heavy-gate.sh'), *admission, '--', *command],
                                env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(proc)
        _, self.last_stderr = self.finish(proc)
        return json.loads(seen.read_text())

    def test_cap_xcodebuild_test_command_injects_and_clamps(self):
        cases = [
            (['xcodebuild', 'test'],
             ['xcodebuild', '-parallel-testing-enabled', 'NO', 'test']),
            (['xcodebuild', 'test-without-building', '-scheme', 'App'],
             ['xcodebuild', '-parallel-testing-enabled', 'NO', 'test-without-building', '-scheme', 'App']),
            (['/usr/bin/xcodebuild', '-project', 'App.xcodeproj', '-scheme', 'App',
              '-destination', 'platform=iOS Simulator,name=iPhone 16', 'test'],
             ['/usr/bin/xcodebuild', '-parallel-testing-enabled', 'NO', '-project', 'App.xcodeproj',
              '-scheme', 'App', '-destination', 'platform=iOS Simulator,name=iPhone 16', 'test']),
            (['xcodebuild', 'clean', 'test', '-scheme', 'App'],
             ['xcodebuild', '-parallel-testing-enabled', 'NO', 'clean', 'test', '-scheme', 'App']),
            (['xcodebuild', 'build-for-testing', 'test-without-building', '-scheme', 'App'],
             ['xcodebuild', '-parallel-testing-enabled', 'NO', 'build-for-testing',
              'test-without-building', '-scheme', 'App']),
            (['xcodebuild', '-only-testing:AppTests/Foo', 'test'],
             ['xcodebuild', '-parallel-testing-enabled', 'NO', '-only-testing:AppTests/Foo', 'test']),
            (['xcodebuild', '-only-testing', 'AppTests/Foo', 'test'],
             ['xcodebuild', '-parallel-testing-enabled', 'NO', '-only-testing', 'AppTests/Foo', 'test']),
            (['xcodebuild', 'test', '-scheme', 'App', '-parallel-testing-enabled', 'YES'],
             ['xcodebuild', 'test', '-scheme', 'App', '-parallel-testing-enabled', 'NO']),
            (['xcodebuild', 'test-without-building', '-parallel-testing-enabled', 'YES', '-scheme', 'App'],
             ['xcodebuild', 'test-without-building', '-parallel-testing-enabled', 'NO', '-scheme', 'App']),
            (['xcodebuild', 'test', '-parallel-testing-enabled', 'yes'],
             ['xcodebuild', 'test', '-parallel-testing-enabled', 'NO']),
            (['xcodebuild', 'test', '-parallel-testing-enabled', 'NO', '-parallel-testing-enabled', 'YES'],
             ['xcodebuild', 'test', '-parallel-testing-enabled', 'NO', '-parallel-testing-enabled', 'NO']),
            (['xcodebuild', 'test', '-scheme', 'App', '-parallel-testing-enabled', 'NO'],
             ['xcodebuild', 'test', '-scheme', 'App', '-parallel-testing-enabled', 'NO']),
            (['xcodebuild', 'test', '-parallel-testing-enabled'],
             ['xcodebuild', 'test', '-parallel-testing-enabled', 'NO']),
            (['xcodebuild', 'test', '-parallel-testing-enabled=YES'],
             ['xcodebuild', 'test', '-parallel-testing-enabled=NO']),
            (['xcrun', 'xcodebuild', 'test', '-scheme', 'App'],
             ['xcrun', 'xcodebuild', '-parallel-testing-enabled', 'NO', 'test', '-scheme', 'App']),
            (['xcrun', '--sdk', 'iphonesimulator', 'xcodebuild', 'test-without-building', '-scheme', 'App'],
             ['xcrun', '--sdk', 'iphonesimulator', 'xcodebuild', '-parallel-testing-enabled', 'NO',
              'test-without-building', '-scheme', 'App']),
            (['xcrun', '-sdk', 'iphonesimulator', 'xcodebuild', 'test', '-scheme', 'App'],
             ['xcrun', '-sdk', 'iphonesimulator', 'xcodebuild', '-parallel-testing-enabled', 'NO',
              'test', '-scheme', 'App']),
            (['xcrun', '-sdk', 'iphonesimulator', 'xcodebuild', 'test-without-building', '-scheme', 'App'],
             ['xcrun', '-sdk', 'iphonesimulator', 'xcodebuild', '-parallel-testing-enabled', 'NO',
              'test-without-building', '-scheme', 'App']),
            (['xcrun', '--toolchain', 'default', 'xcodebuild', 'test', '-scheme', 'App'],
             ['xcrun', '--toolchain', 'default', 'xcodebuild', '-parallel-testing-enabled', 'NO',
              'test', '-scheme', 'App']),
            (['xcrun', '-toolchain', 'default', 'xcodebuild', 'test', '-scheme', 'App'],
             ['xcrun', '-toolchain', 'default', 'xcodebuild', '-parallel-testing-enabled', 'NO',
              'test', '-scheme', 'App']),
            (['xcrun', '-sdk', 'iphonesimulator', '-toolchain', 'default', 'xcodebuild', 'test', '-scheme', 'App'],
             ['xcrun', '-sdk', 'iphonesimulator', '-toolchain', 'default', 'xcodebuild',
              '-parallel-testing-enabled', 'NO', 'test', '-scheme', 'App']),
            (['env', 'CI=1', 'xcodebuild', 'test', '-scheme', 'App'],
             ['env', 'CI=1', 'xcodebuild', '-parallel-testing-enabled', 'NO', 'test', '-scheme', 'App']),
            (['timeout', '600', 'xcodebuild', 'test', '-scheme', 'App'],
             ['timeout', '600', 'xcodebuild', '-parallel-testing-enabled', 'NO', 'test', '-scheme', 'App']),
            (['gtimeout', '-k', '5', '600', 'xcodebuild', 'test', '-scheme', 'App'],
             ['gtimeout', '-k', '5', '600', 'xcodebuild', '-parallel-testing-enabled', 'NO', 'test', '-scheme', 'App']),
            (['timeout', '600', 'bash', '-c', 'xcodebuild test -scheme App'],
             ['timeout', '600', 'bash', '-c', 'xcodebuild -parallel-testing-enabled NO test -scheme App']),
            (['timeout', '-k', '5', '-s', 'TERM', '600', 'bash', '-c', 'xcodebuild test-without-building -scheme App'],
             ['timeout', '-k', '5', '-s', 'TERM', '600', 'bash', '-c',
              'xcodebuild -parallel-testing-enabled NO test-without-building -scheme App']),
            (['nice', 'bash', '-c', 'xcodebuild test -scheme App'],
             ['nice', 'bash', '-c', 'xcodebuild -parallel-testing-enabled NO test -scheme App']),
            (['nice', '-n', '5', 'bash', '-c', 'xcodebuild test -scheme App -parallel-testing-enabled YES'],
             ['nice', '-n', '5', 'bash', '-c', 'xcodebuild test -scheme App -parallel-testing-enabled NO']),
            (['timeout', '600', 'bash', '-c', 'xcrun -sdk iphonesimulator xcodebuild test -scheme App'],
             ['timeout', '600', 'bash', '-c',
              'xcrun -sdk iphonesimulator xcodebuild -parallel-testing-enabled NO test -scheme App']),
            (['nice', '-n', '5', 'bash', '-c', 'xcrun -toolchain default xcodebuild test -scheme App'],
             ['nice', '-n', '5', 'bash', '-c',
              'xcrun -toolchain default xcodebuild -parallel-testing-enabled NO test -scheme App']),
            (['timeout', '600', 'env', '-S', "bash -c 'xcodebuild test -scheme App'"],
             ['timeout', '600', 'env', '-S', "bash -c 'xcodebuild -parallel-testing-enabled NO test -scheme App'"]),
            (['env', '-S', "bash -c 'xcodebuild test -scheme App'"],
             ['env', '-S', "bash -c 'xcodebuild -parallel-testing-enabled NO test -scheme App'"]),
            (['env', '-i', '-S', 'xcodebuild test -parallel-testing-enabled YES'],
             ['env', '-i', '-S', 'xcodebuild test -parallel-testing-enabled NO']),
            (['bash', '-c', 'cd ios && xcodebuild test -scheme App 2>&1 | tail -20'],
             ['bash', '-c', 'cd ios && xcodebuild -parallel-testing-enabled NO test -scheme App 2>&1 | tail -20']),
            (['bash', '-c', 'xcodebuild test-without-building -scheme App -parallel-testing-enabled YES'],
             ['bash', '-c', 'xcodebuild test-without-building -scheme App -parallel-testing-enabled NO']),
            (['bash', '-c', 'xcodebuild test -scheme App -parallel-testing-enabled "$PAR"'],
             ['bash', '-c', 'xcodebuild test -scheme App -parallel-testing-enabled NO']),
            (['bash', '-c', 'xcodebuild test -scheme App -parallel-testing-enabled $(echo YES)'],
             ['bash', '-c', 'xcodebuild test -scheme App -parallel-testing-enabled NO']),
            (['bash', '-c', 'out=$(xcodebuild test -scheme App 2>&1); echo "$out"'],
             ['bash', '-c', 'out=$(xcodebuild -parallel-testing-enabled NO test -scheme App 2>&1); echo "$out"']),
            (['bash', '-c', 'cd ios && \\\n  xcodebuild test -scheme App'],
             ['bash', '-c', 'cd ios && \\\n  xcodebuild -parallel-testing-enabled NO test -scheme App']),
            (['bash', '-c', 'xcodebuild build -scheme App && xcodebuild test-without-building -scheme App'],
             ['bash', '-c', 'xcodebuild build -scheme App && xcodebuild -parallel-testing-enabled NO test-without-building -scheme App']),
            (['bash', '-c', "cat <<'EOF'\nxcodebuild test\nEOF\nxcodebuild test -scheme App"],
             ['bash', '-c', "cat <<'EOF'\nxcodebuild test\nEOF\nxcodebuild -parallel-testing-enabled NO test -scheme App"]),
        ]
        for argv, expected in cases:
            with self.subTest(argv=argv):
                self.assertEqual(module.cap_xcodebuild_test_command(argv), expected)

    def test_non_test_xcodebuild_commands_pass_through_unchanged(self):
        untouched = [
            ['xcodebuild', 'build', '-scheme', 'App'],
            ['xcodebuild', 'archive', '-scheme', 'App', '-archivePath', 'build/App.xcarchive'],
            ['xcodebuild', 'build-for-testing', '-scheme', 'App'],
            ['xcodebuild', 'clean', 'build', '-scheme', 'App'],
            ['xcodebuild', 'build', '-scheme', 'test'],
            ['xcodebuild', 'archive', '-configuration', 'test'],
            ['xcodebuild', 'build', '-derivedDataPath', 'test-without-building'],
            ['xcodebuild', 'build', '-parallel-testing-enabled', 'YES'],
            ['xcodebuild', '-exportArchive', '-archivePath', 'test', '-exportPath', 'test',
             '-exportOptionsPlist', 'test'],
            ['xcodebuild', '-showBuildSettings', '-scheme', 'test'],
            ['xcodebuild', '-list', '-project', 'App.xcodeproj'],
            ['xcodebuild', '-version'],
            ['xcrun', '--find', 'xcodebuild', 'test'],
            ['xcrun', '-find', 'xcodebuild', 'test'],
            ['xcrun', '-sdk', 'iphonesimulator', '-find', 'xcodebuild', 'test'],
            ['xcrun', '-sdk', 'iphonesimulator', 'xcodebuild', 'build', '-scheme', 'App'],
            ['xcrun', '-toolchain', 'default', 'xcodebuild', 'archive', '-scheme', 'App'],
            ['xcrun', '-sdk', 'iphonesimulator', 'simctl', 'boot', 'ABCD'],
            ['xcrun', 'simctl', 'boot', 'ABCD'],
            ['timeout', '600', 'bash', '-c', 'xcodebuild build -scheme App'],
            ['nice', 'bash', '-c', 'xcodebuild archive -scheme App'],
            ['nice', '-n', '5', 'bash', '-c', 'echo xcodebuild test'],
            ['timeout', '600', 'bash', '--', '-c', 'xcodebuild test -scheme App'],
            ['echo', 'xcodebuild', 'test'],
            ['bash', '-c', 'xcodebuild build -scheme App && xcodebuild archive -scheme App'],
            ['bash', '-c', '# xcodebuild test\necho done'],
            ['bash', '-c', "cat <<'EOF'\nxcodebuild test\nEOF"],
        ]
        for argv in untouched:
            with self.subTest(argv=argv):
                self.assertEqual(module.cap_xcodebuild_test_command(argv), argv)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            unparseable = ['bash', '-c', "echo 'unclosed && xcodebuild test"]
            self.assertEqual(module.cap_xcodebuild_test_command(unparseable), unparseable)
        self.assertIn('could not parse shell script', err.getvalue())

    def test_gate_wraps_xcodebuild_test_and_leaves_build_and_archive_unchanged(self):
        self.config(2)
        self.assertEqual(
            self.run_xcode_gate(['xcodebuild', 'test', '-scheme', 'App']),
            ['-parallel-testing-enabled', 'NO', 'test', '-scheme', 'App'])
        self.assertIn('heavy-gate: xcodebuild -parallel-testing-enabled NO', self.last_stderr)

        self.assertEqual(
            self.run_xcode_gate(['xcodebuild', 'test-without-building', '-scheme', 'App']),
            ['-parallel-testing-enabled', 'NO', 'test-without-building', '-scheme', 'App'])
        self.assertIn('heavy-gate: xcodebuild -parallel-testing-enabled NO', self.last_stderr)

        self.assertEqual(
            self.run_xcode_gate(['xcodebuild', 'test', '-scheme', 'App', '-parallel-testing-enabled', 'YES']),
            ['test', '-scheme', 'App', '-parallel-testing-enabled', 'NO'])
        self.assertIn('heavy-gate: xcodebuild -parallel-testing-enabled NO', self.last_stderr)

        self.assertEqual(
            self.run_xcode_gate(['xcodebuild', 'test', '-scheme', 'App', '-parallel-testing-enabled', 'NO']),
            ['test', '-scheme', 'App', '-parallel-testing-enabled', 'NO'])
        self.assertNotIn('heavy-gate: xcodebuild -parallel-testing-enabled NO', self.last_stderr)

        self.assertEqual(
            self.run_xcode_gate(['bash', '-c', 'xcodebuild test -scheme App']),
            ['-parallel-testing-enabled', 'NO', 'test', '-scheme', 'App'])
        self.assertIn('heavy-gate: xcodebuild -parallel-testing-enabled NO', self.last_stderr)

        self.assertEqual(
            self.run_xcode_gate(['xcodebuild', 'test', '-scheme', 'App'], measure=True),
            ['-parallel-testing-enabled', 'NO', 'test', '-scheme', 'App'])
        self.assertIn('heavy-gate: xcodebuild -parallel-testing-enabled NO', self.last_stderr)

        self.assertEqual(
            self.run_xcode_gate(['xcodebuild', 'build', '-scheme', 'App']),
            ['build', '-scheme', 'App'])
        self.assertNotIn('-parallel-testing-enabled', self.last_stderr)

        self.assertEqual(
            self.run_xcode_gate(['xcodebuild', 'archive', '-scheme', 'App']),
            ['archive', '-scheme', 'App'])
        self.assertNotIn('-parallel-testing-enabled', self.last_stderr)


suite = unittest.TestSuite([unittest.defaultTestLoader.loadTestsFromTestCase(GateTests),
                           unittest.defaultTestLoader.loadTestsFromTestCase(LightOnlyHostTests),
                           unittest.defaultTestLoader.loadTestsFromTestCase(SimulatorSlotTests),
                           unittest.defaultTestLoader.loadTestsFromTestCase(ReleaseTests),
                           unittest.defaultTestLoader.loadTestsFromTestCase(FullSuiteLockTests),
                           unittest.defaultTestLoader.loadTestsFromTestCase(CalibrationMathTests),
                           unittest.defaultTestLoader.loadTestsFromTestCase(BunTestParallelCapTests),
                           unittest.defaultTestLoader.loadTestsFromTestCase(XcodebuildParallelCapTests)])
if os.environ.get('HEAVY_GATE_TEST_FILTER'):
    names = os.environ['HEAVY_GATE_TEST_FILTER'].split(',')
    suite = unittest.TestSuite(test for group in suite for test in group
                               if any(name in test.id() for name in names))
    if not suite.countTestCases():
        raise ValueError('test filter matched no cases')
result = unittest.TextTestRunner(verbosity=2).run(suite)
print(f'passed {result.testsRun-len(result.failures)-len(result.errors)}, failed {len(result.failures)+len(result.errors)}')
sys.exit(not result.wasSuccessful())
PY
