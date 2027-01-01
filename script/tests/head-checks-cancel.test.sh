#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# A cancelled head-checks run must leave no step process behind, gated or not, on TERM, INT and KILL.
set -euo pipefail
script=$(cd "$(dirname "$0")/.." && pwd)
python3 - "$script/head-checks.sh" "$script/heavy-gate.py" <<'PY'
import json, os, pathlib, shutil, signal, subprocess, sys, tempfile, time
runner, gate = sys.argv[1], sys.argv[2]
passed = failed = 0

def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    try:
        state = subprocess.check_output(['ps', '-o', 'stat=', '-p', str(pid)], text=True).strip()
    except subprocess.CalledProcessError:
        return False
    return not state.startswith('Z')

def gone_within(pid, seconds):
    deadline = time.time() + seconds
    while alive(pid) and time.time() < deadline:
        time.sleep(0.1)
    return not alive(pid)

def wait_for(predicate, seconds):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.1)
    return None

def read_pid(path):
    try:
        text = path.read_text().strip()
    except FileNotFoundError:
        return None
    return int(text) if text.isdigit() else None

with tempfile.TemporaryDirectory() as temp:
    root = pathlib.Path(temp); repo = root/'fixture'; repo.mkdir()
    home = root/'home'
    slot_root = home/'.cache/heavy-gate'
    reader = root/'reader'
    reader.write_text('#!/usr/bin/env bash\ncase "$1" in hardware) echo "12 8 1000000000";; model) echo fixture;; *) echo "0 90";; esac\n'); reader.chmod(0o755)
    def git(*args):
        return subprocess.check_output(['git', '-C', str(repo), *args], text=True, stderr=subprocess.DEVNULL).strip()
    git('init', '-q'); git('config', 'user.name', 'Fixture'); git('config', 'user.email', 'fixture@example.invalid')
    (repo/'code.txt').write_text('base\n'); git('add', '.'); git('commit', '-qm', 'base'); base = git('rev-parse', 'HEAD'); git('update-ref', 'refs/remotes/origin/main', base)
    (repo/'.agents').mkdir(); conf = repo/'.agents/head-checks.conf'
    env = dict(os.environ, HOME=str(home), HEAVY_GATE_READER=str(reader), HEAVY_GATE_POLL_SECONDS='0.05', HEAD_CHECKS_WAIT_SECONDS='0')
    env.pop('HEAD_CHECKS_SLOTS', None)
    tmpdir = root/'tmp'
    env['TMPDIR'] = str(tmpdir)

    def claimed_slots():
        # The same slot-* directories Slots.claim and stuck_slot_names read.
        return sorted(p.name for p in slot_root.glob('slot-*'))

    def case(name, step, signals, ready='pidfile', kill=False, max_exit=None, setup=None, check=None, after=None):
        """signals: (delay seconds, signal) pairs sent to head-checks alone, after the step is ready."""
        global passed, failed
        slug = name.replace(' ', '-')
        pidfile = root/(slug + '.pid'); readyfile = root/(slug + '.ready')
        pidfile.unlink(missing_ok=True); readyfile.unlink(missing_ok=True)
        shutil.rmtree(tmpdir, ignore_errors=True); tmpdir.mkdir()
        conf.write_text(step.replace('PIDFILE', str(pidfile)).replace('READYFILE', str(readyfile)) + '\n')
        (repo/'code.txt').write_text(name + '\n'); git('add', '.'); git('commit', '-qm', name)
        sha = git('rev-parse', 'HEAD')
        holder = setup() if setup else None
        proc = subprocess.Popen(['bash', runner, '--repo', str(repo), '--ref', sha, '--base', base, '--config', str(conf)],
                                env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True, preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
        problems = []
        if ready == 'pidfile':
            started = wait_for(lambda: read_pid(pidfile), 30)
        elif ready == 'readyfile':
            started = wait_for(readyfile.exists, 30)
        else:
            started = wait_for(ready, 30)
        if not started:
            failed += 1; print('FAIL', name, 'step never started')
            for pgid in (proc.pid, holder.pid if holder else None):
                if pgid:
                    try: os.killpg(pgid, signal.SIGKILL)
                    except (ProcessLookupError, PermissionError): pass
            proc.communicate(); return
        first = time.time()
        for delay, sig in signals:
            time.sleep(delay)
            os.kill(proc.pid, sig)
        if check:
            problems += check(pidfile, started)
        else:
            child = wait_for(lambda: read_pid(pidfile), 5) if ready == 'readyfile' else started
            if child is None:
                problems.append('step wrote no PIDFILE')
            elif not gone_within(child, 10 if kill else 15):
                problems.append(f'child {child} survived')
                os.kill(child, signal.SIGKILL)
        if kill:
            # finish cannot run after KILL: only the step must be gone.
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            proc.communicate()
        else:
            try:
                out, _ = proc.communicate(timeout=30)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                out, _ = proc.communicate()
                problems.append('head-checks did not exit')
            else:
                took = time.time() - first
                if max_exit is not None and took > max_exit:
                    problems.append(f'head-checks took {took:.1f}s to exit (limit {max_exit}s)')
                if proc.returncode == 0:
                    problems.append('exit status is 0')
                if not any(l.startswith('Checks: FAIL head=' + sha) for l in out.splitlines()):
                    problems.append('no "Checks: FAIL head=<sha>" line')
                locks = [p.name for p in (home/'orca/workspaces/fixture').glob('*.lock')]
                if locks:
                    problems.append('lock left: ' + ', '.join(locks))
                temps = [p.name for p in tmpdir.glob('tmp.*')]
                if temps:
                    problems.append('temp files left: ' + ', '.join(temps))
        if after:
            problems += after()
        if holder:
            try: os.killpg(holder.pid, signal.SIGTERM)
            except (ProcessLookupError, PermissionError): pass
            holder.wait(timeout=10)
        if problems:
            failed += 1; print('FAIL', name, '; '.join(problems))
        else:
            passed += 1; print('ok  ', name)

    gated = ': playwright; sleep 300 & echo $! > PIDFILE; wait'
    plain = 'sleep 300 & echo $! > PIDFILE; wait'
    case('gated step dies on TERM', gated, [(0, signal.SIGTERM)])
    case('plain step dies on TERM', plain, [(0, signal.SIGTERM)])
    case('gated step dies on INT', gated, [(0, signal.SIGINT)])
    case('gated step dies on KILL of head-checks', gated, [(0, signal.SIGKILL)], kill=True)

    case('plain step child started on TERM dies',
         "trap 'sleep 300 & echo $! > PIDFILE; wait' TERM; : > READYFILE; sleep 300 & wait",
         [(0, signal.SIGTERM)], ready='readyfile')

    def slot_free():
        held = claimed_slots()
        return ['slot still claimed under ~/.cache/heavy-gate: ' + ', '.join(held)] if held else []
    case('gated step releases its slot when its child ignores TERM',
         ': playwright; (trap "" TERM; exec sleep 300) & echo $! > PIDFILE; wait',
         [(0, signal.SIGTERM)], after=slot_free)
    for path in slot_root.glob('slot-*'):
        shutil.rmtree(path, ignore_errors=True)

    def slot_released():
        # The gate releases its slot just after its child dies, so wait for it.
        if wait_for(lambda: not claimed_slots(), 5):
            return []
        return ['slot still claimed under ~/.cache/heavy-gate: ' + ', '.join(claimed_slots())]
    case('gated step releases its slot when its child ignores TERM and head-checks is KILLed',
         ': playwright; (trap "" TERM; exec sleep 300) & echo $! > PIDFILE; wait',
         [(0, signal.SIGKILL)], kill=True, after=slot_released)
    for path in slot_root.glob('slot-*'):
        shutil.rmtree(path, ignore_errors=True)

    case('plain step dies on KILL of head-checks', plain, [(0, signal.SIGKILL)], kill=True)

    case('plain step dies when head-checks is KILLed during its TERM grace',
         '(trap "" TERM; exec sleep 300) & echo $! > PIDFILE; wait',
         [(0, signal.SIGTERM), (1, signal.SIGKILL)], kill=True)

    case('INT then TERM still cleans up', '(trap "" TERM; exec sleep 300) & echo $! > PIDFILE; wait',
         [(0, signal.SIGINT), (1, signal.SIGTERM)], max_exit=6.5)

    def hold_every_slot():
        holder = subprocess.Popen(['python3', gate, 'gate', '--weight', '2', '--', 'sleep', '60'], env=env,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        if not wait_for(lambda: len(claimed_slots()) == 2, 10):
            print('     ', 'slot holder never claimed both slots')
        return holder
    def queued_gate():
        for record in (slot_root/'waiting').glob('*'):
            if not record.name.startswith('.'):
                try:
                    return json.loads(record.read_text())['pid']
                except (OSError, ValueError, KeyError):
                    pass
        return None
    def left_queue(pidfile, gate_pid):
        problems = []
        if not gone_within(gate_pid, 10):
            problems.append(f'queued gate {gate_pid} survived'); os.kill(gate_pid, signal.SIGKILL)
        if pidfile.exists():
            problems.append('gated command ran')
        return problems
    case('queued gated step leaves the queue on KILL of head-checks', ': playwright; echo $$ > PIDFILE; sleep 300',
         [(0, signal.SIGKILL)], ready=queued_gate, kill=True, setup=hold_every_slot, check=left_queue)

    binpath = root/'bin'; binpath.mkdir()
    gh_bin = binpath/'gh'
    gh_bin.write_text('''#!/usr/bin/env python3
import json, os, sys
if len(sys.argv) >= 3 and sys.argv[1] == "pr" and sys.argv[2] == "view":
    print(json.dumps({
        "state": "OPEN",
        "headRefOid": os.environ["GH_HEAD"],
        "baseRefOid": os.environ["GH_BASE"],
        "headRefName": "",
        "title": "fixture",
        "comments": [],
    }))
elif len(sys.argv) >= 3 and sys.argv[1] == "pr" and sys.argv[2] == "comment":
    body = open(sys.argv[sys.argv.index("--body-file") + 1]).read()
    with open(os.environ["GH_COMMENTS"], "a") as fh:
        fh.write(body)
        if not body.endswith("\\n"):
            fh.write("\\n")
else:
    sys.exit(1)
''')
    gh_bin.chmod(0o755)

    def read_ppid(pid):
        try:
            out = subprocess.check_output(['ps', '-o', 'ppid=', '-p', str(pid)], text=True).strip()
        except subprocess.CalledProcessError:
            return None
        return int(out) if out.isdigit() else None

    def waiting_records():
        waiting = slot_root/'waiting'
        if not waiting.exists():
            return []
        return sorted(p.name for p in waiting.iterdir() if not p.name.startswith('.'))

    def check_worktrees():
        ws = home/'orca/workspaces/fixture'
        if not ws.exists():
            return []
        return sorted(p.name for p in ws.glob('_checks-run-*'))

    def check_locks():
        ws = home/'orca/workspaces/fixture'
        if not ws.exists():
            return []
        return sorted(p.name for p in ws.glob('*.lock'))

    def wrapper_case(name, step, sig, queued=False):
        """Send sig to the CI wrapper shell only, never to head-checks.sh."""
        global passed, failed
        slug = name.replace(' ', '-')
        pidfile = root/(slug + '.pid')
        outfile = root/(slug + '.out')
        comments = root/(slug + '.comments')
        for p in (pidfile, outfile, comments):
            p.unlink(missing_ok=True)
        shutil.rmtree(tmpdir, ignore_errors=True); tmpdir.mkdir()
        conf.write_text(step.replace('PIDFILE', str(pidfile)) + '\n')
        (repo/'code.txt').write_text(name + '\n'); git('add', '.'); git('commit', '-qm', name)
        sha = git('rev-parse', 'HEAD')
        case_env = dict(env, PATH=f'{binpath}:{env["PATH"]}', GH_HEAD=sha, GH_BASE=base,
                        GH_COMMENTS=str(comments), HEAD_CHECKS_TRIGGER_REVIEW='0', GITHUB_ACTIONS='true')
        holder = hold_every_slot() if queued else None
        with open(outfile, 'w') as out_fh:
            wrapper = subprocess.Popen(
                ['bash', '-c', 'bash "$1" "${@:2}"; rc=$?; exit "$rc"', '_', runner, '--repo', str(repo), '--pr', '7'],
                env=case_env, stdout=out_fh, stderr=subprocess.DEVNULL, start_new_session=True)
        problems = []
        started = wait_for(queued_gate if queued else (lambda: read_pid(pidfile)), 30)
        head_lock_pid = home/'orca/workspaces/fixture'/f'_checks-pr7-{sha[:12]}.lock'/'pid'
        hc_pid = read_pid(head_lock_pid)
        if not started or not hc_pid:
            failed += 1; print('FAIL', name, 'step or head-checks never started')
            for pgid in (wrapper.pid, hc_pid, started if isinstance(started, int) else None, holder.pid if holder else None):
                if pgid:
                    try: os.killpg(pgid, signal.SIGKILL)
                    except (ProcessLookupError, PermissionError): pass
                    try: os.kill(pgid, signal.SIGKILL)
                    except (ProcessLookupError, PermissionError): pass
            wrapper.wait(timeout=10)
            if holder: holder.wait(timeout=10)
            return
        if hc_pid == wrapper.pid:
            problems.append('wrapper exec-replaced itself with head-checks')
        elif read_ppid(hc_pid) != wrapper.pid:
            problems.append(f'head-checks ppid is {read_ppid(hc_pid)}, expected wrapper {wrapper.pid}')
        first = time.time()
        os.kill(wrapper.pid, sig)
        wrapper.wait(timeout=10)
        if not gone_within(hc_pid, 10):
            problems.append(f'head-checks {hc_pid} survived past 10s (ppid={read_ppid(hc_pid)})')
            try: os.kill(hc_pid, signal.SIGKILL)
            except ProcessLookupError: pass
        took = time.time() - first
        if not problems and took > 10:
            problems.append(f'head-checks took {took:.1f}s to exit (limit 10s)')
        if queued:
            if not gone_within(started, max(0.5, 10 - (time.time() - first))):
                problems.append(f'queued gate {started} survived')
                try: os.kill(started, signal.SIGKILL)
                except ProcessLookupError: pass
            if waiting_records():
                problems.append('queue entry left: ' + ', '.join(waiting_records()))
            if pidfile.exists():
                problems.append('gated command ran after wrapper cancel')
        else:
            if not gone_within(started, max(0.5, 10 - (time.time() - first))):
                problems.append(f'step child {started} survived')
                try: os.kill(started, signal.SIGKILL)
                except ProcessLookupError: pass
            if not wait_for(lambda: not claimed_slots(), 3):
                problems.append('slot still claimed under ~/.cache/heavy-gate: ' + ', '.join(claimed_slots()))
        if not problems:
            if check_worktrees():
                problems.append('worktree left: ' + ', '.join(check_worktrees()))
            if check_locks():
                problems.append('lock left: ' + ', '.join(check_locks()))
            temps = [p.name for p in tmpdir.glob('tmp.*')]
            if temps:
                problems.append('temp files left: ' + ', '.join(temps))
            out_text = outfile.read_text() if outfile.exists() else ''
            if any(l.startswith('Checks: PASS') for l in out_text.splitlines()):
                problems.append('printed Checks: PASS after wrapper cancel')
            if not any(l.startswith('Checks: FAIL head=' + sha) for l in out_text.splitlines()):
                problems.append('no "Checks: FAIL head=<sha>" line')
            comment_text = comments.read_text() if comments.exists() else ''
            if any(l.startswith('Checks: PASS') for l in comment_text.splitlines()):
                problems.append('posted Checks: PASS after wrapper cancel')
        if holder:
            try: os.killpg(holder.pid, signal.SIGTERM)
            except (ProcessLookupError, PermissionError): pass
            holder.wait(timeout=10)
        for path in slot_root.glob('slot-*'):
            shutil.rmtree(path, ignore_errors=True)
        for path in (slot_root/'waiting').glob('*'):
            path.unlink(missing_ok=True)
        for wt in (home/'orca/workspaces/fixture').glob('_checks-run-*'):
            shutil.rmtree(wt, ignore_errors=True)
        for lk in (home/'orca/workspaces/fixture').glob('*.lock'):
            shutil.rmtree(lk, ignore_errors=True)
        if problems:
            failed += 1; print('FAIL', name, '; '.join(problems))
        else:
            passed += 1; print('ok  ', name)

    queued_step = ': playwright; echo $$ > PIDFILE; sleep 300'
    wrapper_case('CI wrapper TERM stops queued gated step', queued_step, signal.SIGTERM, queued=True)
    wrapper_case('CI wrapper KILL stops queued gated step', queued_step, signal.SIGKILL, queued=True)
    wrapper_case('CI wrapper TERM stops running gated step', gated, signal.SIGTERM, queued=False)
    wrapper_case('CI wrapper KILL stops running gated step', gated, signal.SIGKILL, queued=False)

    def detached_case(name, github_actions, start_at_pid1):
        """A run outside CI whose starter exits, or a CI run already at PPID 1, must finish and post Checks: PASS."""
        global passed, failed
        slug = name.replace(' ', '-')
        hc_pidfile = root/(slug + '.hcpid')
        start_ppidfile = root/(slug + '.ppid')
        outfile = root/(slug + '.out')
        comments = root/(slug + '.comments')
        for p in (hc_pidfile, start_ppidfile, outfile, comments):
            p.unlink(missing_ok=True)
        shutil.rmtree(tmpdir, ignore_errors=True); tmpdir.mkdir()
        conf.write_text('sleep 2; echo ok\n')
        (repo/'code.txt').write_text(name + '\n'); git('add', '.'); git('commit', '-qm', name)
        sha = git('rev-parse', 'HEAD')
        case_env = dict(env, PATH=f'{binpath}:{env["PATH"]}', GH_HEAD=sha, GH_BASE=base,
                        GH_COMMENTS=str(comments), HEAD_CHECKS_TRIGGER_REVIEW='0')
        if github_actions:
            case_env['GITHUB_ACTIONS'] = 'true'
        else:
            case_env.pop('GITHUB_ACTIONS', None)
        if start_at_pid1:
            inner = (
                'for _ in $(seq 1 60); do [ "$(ps -o ppid= -p $$ | tr -d " ")" = 1 ] && break; sleep 0.05; done; '
                'ps -o ppid= -p $$ | tr -d " " > "$1"; '
                'exec bash "$2" --repo "$3" --pr 7 </dev/null >"$4" 2>/dev/null'
            )
            launcher = 'bash -c "$1" _ "$2" "$3" "$4" "$5" </dev/null >/dev/null 2>&1 & printf "%s\\n" "$!" > "$6"'
            starter = subprocess.Popen(
                ['bash', '-c', launcher, '_', inner, str(start_ppidfile), runner, str(repo), str(outfile), str(hc_pidfile)],
                env=case_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        else:
            launcher = 'bash "$2" --repo "$3" --pr 7 </dev/null >"$4" 2>/dev/null & printf "%s\\n" "$!" > "$1"'
            starter = subprocess.Popen(
                ['bash', '-c', launcher, '_', str(hc_pidfile), runner, str(repo), str(outfile)],
                env=case_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        starter.wait(timeout=10)
        problems = []
        hc_pid = wait_for(lambda: read_pid(hc_pidfile), 10)
        if not hc_pid:
            problems.append('head-checks PID never recorded')
        else:
            if start_at_pid1:
                sp = wait_for(lambda: read_pid(start_ppidfile), 10)
                if sp != 1:
                    problems.append(f'expected start ppid 1, got {sp}')
            if not gone_within(hc_pid, 30):
                problems.append(f'head-checks {hc_pid} did not finish within 30s')
                try: os.kill(hc_pid, signal.SIGKILL)
                except ProcessLookupError: pass
        if not problems:
            out_text = outfile.read_text() if outfile.exists() else ''
            comment_text = comments.read_text() if comments.exists() else ''
            if not any(l.startswith('Checks: PASS head=' + sha) for l in out_text.splitlines()):
                problems.append('did not print Checks: PASS')
            if not any(l.startswith('Checks: PASS head=' + sha) for l in comment_text.splitlines()):
                problems.append('did not post Checks: PASS')
            if check_worktrees():
                problems.append('worktree left: ' + ', '.join(check_worktrees()))
            if check_locks():
                problems.append('lock left: ' + ', '.join(check_locks()))
        if problems:
            failed += 1; print('FAIL', name, '; '.join(problems))
        else:
            passed += 1; print('ok  ', name)

    detached_case('non-CI detached start keeps running and posts result', github_actions=False, start_at_pid1=False)
    detached_case('CI start already at parent PID 1 keeps running and posts result', github_actions=True, start_at_pid1=True)
print(f'passed {passed}, failed {failed}')
sys.exit(bool(failed))
PY
