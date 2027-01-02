#!/usr/bin/env python3
"""heavy-gate.py admits a weight above the host's slot count by taking every slot (#2812), and prints that count (#2941)."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent / 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()  # before any test sets HOME

SCRIPT = Path(__file__).resolve().parents[1]
READER = '''#!/usr/bin/env bash
case "$1" in
  hardware) printf '12 8 1073741824\\n' ;;
  model) printf 'fixture\\n' ;;
  *) printf '0 90\\n' ;;
esac
'''


class WeightAboveSlots(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        reader = self.root / 'reader'
        reader.write_text(READER)
        reader.chmod(0o755)
        self.env = {k: v for k, v in os.environ.items()
                    if k not in ('ORCA_DISPATCH_ID', 'ORCA_TERMINAL_HANDLE', 'HEAVY_GATE_DISPATCH_ID',
                                 'HEAVY_GATE_TOKEN', 'HEAVY_GATE_CLASS', 'HEAVY_GATE_STATE_DIR')}
        self.env.update(HOME=str(self.root), HEAVY_GATE_READER=str(reader), HEAVY_GATE_POLL_SECONDS='0.05')

    def configure(self, slots):
        fields = {'hw.model': 'fixture', 'hw.ncpu': 12, 'hw.memsize': 1024 ** 3}
        digest = hashlib.sha256(json.dumps(fields, sort_keys=True).encode()).hexdigest()
        path = self.root / '.config/heavy-gate/slots.conf'
        path.parent.mkdir(parents=True)
        path.write_text(f'slots={slots}\nload_max=12\n# fingerprint={digest}\n')

    def gate(self, weight):
        marker = self.root / 'ran'
        result = subprocess.run(['python3', str(SCRIPT / 'heavy-gate.py'), 'gate', '--weight', str(weight),
                                 '--', 'touch', str(marker)],
                                env=self.env, text=True, capture_output=True, timeout=60)
        return result, marker.exists()

    def test_weight_two_runs_on_a_one_slot_host(self):
        self.configure(1)
        result, ran = self.gate(2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(ran)

    def test_zero_weight_is_still_refused(self):
        self.configure(1)
        result, ran = self.gate(0)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('weight must be positive', result.stderr)
        self.assertFalse(ran)

    def files(self):
        return {str(p): p.read_bytes() for p in self.root.rglob('*') if p.is_file()}, sorted(map(str, self.root.rglob('*')))

    def assert_slots(self, expected):
        before = self.files()
        result = subprocess.run(['python3', str(SCRIPT / 'heavy-gate.py'), 'slots'], env=self.env, text=True,
                                capture_output=True, timeout=60)
        self.assertEqual((result.returncode, result.stdout), (0, '%d\n' % expected), result.stderr)
        self.assertEqual(self.files(), before)  # no file changed and no slot taken

    def test_slots_prints_the_configured_number_and_changes_nothing(self):
        self.configure(3)
        self.assert_slots(3)

    def test_slots_prints_2_without_a_config(self):
        self.assert_slots(2)

    def test_slots_prints_2_when_the_fingerprint_differs(self):
        self.configure(3)
        path = self.root / '.config/heavy-gate/slots.conf'
        path.write_text(path.read_text().replace('# fingerprint=', '# fingerprint=0'))
        self.assert_slots(2)


def load_heavy_gate():
    spec = importlib.util.spec_from_file_location('heavy_gate_mod', SCRIPT / 'heavy-gate.py')
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class WrappedShellAndXcrunTests(unittest.TestCase):
    """#3580: wrapped `bash -c` scripts and single-dash `xcrun -sdk`/`-toolchain` get heavy-test limits."""

    def setUp(self):
        self.module = load_heavy_gate()
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        reader = self.root / 'reader'
        reader.write_text(READER)
        reader.chmod(0o755)
        self.bindir = self.root / 'bin'
        self.bindir.mkdir()
        self.env = {k: v for k, v in os.environ.items()
                    if k not in ('ORCA_DISPATCH_ID', 'ORCA_TERMINAL_HANDLE', 'HEAVY_GATE_DISPATCH_ID',
                                 'HEAVY_GATE_TOKEN', 'HEAVY_GATE_CLASS', 'HEAVY_GATE_STATE_DIR')}
        self.env.update(
            HOME=str(self.root),
            HEAVY_GATE_READER=str(reader),
            HEAVY_GATE_POLL_SECONDS='0.05',
            PATH=f'{self.bindir}:{os.environ["PATH"]}',
        )

    def install_recorder(self, name):
        seen = self.root / f'{name}-argv.json'
        seen.unlink(missing_ok=True)
        shim = self.bindir / name
        shim.write_text(
            f'#!{sys.executable}\n'
            'import json, pathlib, sys\n'
            f'pathlib.Path({str(seen)!r}).write_text(json.dumps(sys.argv[1:]))\n'
        )
        shim.chmod(0o755)
        return seen

    def install_timeout_shim(self, name='timeout'):
        shim = self.bindir / name
        shim.write_text(
            f'#!{sys.executable}\n'
            'import os, sys\n'
            'args = sys.argv[1:]\n'
            'i = 0\n'
            'while i < len(args) and args[i].startswith("-"):\n'
            '    if args[i] == "--":\n'
            '        i += 1\n'
            '        break\n'
            '    i += 2 if args[i] in ("-s", "--signal", "-k", "--kill-after") else 1\n'
            'i += 1  # skip duration\n'
            'os.execvp(args[i], args[i:])\n'
        )
        shim.chmod(0o755)

    def run_gate(self, command):
        return subprocess.run(
            ['python3', str(SCRIPT / 'heavy-gate.py'), 'gate', '--weight', '1', '--', *command],
            env=self.env, text=True, capture_output=True, timeout=60,
        )

    def test_wrapped_bash_c_bun_suite_gets_same_limits_as_unwrapped(self):
        for prefix in (['timeout', '600'], ['nice'], ['nice', '-n', '5']):
            for script in ('bun run test', 'bun test --parallel=8', 'cd web && bun run test'):
                for cap in (3, 1):
                    unwrapped = self.module.cap_bun_test_command(['bash', '-c', script], cap=cap)
                    wrapped = self.module.cap_bun_test_command([*prefix, 'bash', '-c', script], cap=cap)
                    with self.subTest(prefix=prefix, script=script, cap=cap):
                        self.assertEqual(wrapped, [*prefix, *unwrapped])
                        self.assertTrue(self.module.full_suite([*prefix, 'bash', '-c', script]))

        self.install_timeout_shim()
        for argv, expected in (
            (['timeout', '600', 'bash', '-c', 'bun run test'], ['run', 'test', '--parallel=3']),
            (['nice', 'bash', '-c', 'bun run test'], ['run', 'test', '--parallel=3']),
            (['nice', '-n', '5', 'bash', '-c', 'bun test --parallel=8'], ['test', '--parallel=3']),
        ):
            seen = self.install_recorder('bun')
            res = self.run_gate(argv)
            with self.subTest(e2e=argv):
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(json.loads(seen.read_text()), expected)

    def test_wrapped_bash_c_xcodebuild_test_gets_same_limits_as_unwrapped(self):
        for prefix in (['timeout', '600'], ['nice'], ['nice', '-n', '5']):
            for script in (
                'xcodebuild test -scheme A',
                'xcodebuild test-without-building -scheme A -parallel-testing-enabled YES',
            ):
                unwrapped = self.module.cap_xcodebuild_test_command(['bash', '-c', script])
                wrapped = self.module.cap_xcodebuild_test_command([*prefix, 'bash', '-c', script])
                with self.subTest(prefix=prefix, script=script):
                    self.assertEqual(wrapped, [*prefix, *unwrapped])

        self.install_timeout_shim()
        for argv in (
            ['timeout', '600', 'bash', '-c', 'xcodebuild test -scheme A'],
            ['nice', 'bash', '-c', 'xcodebuild test -scheme A'],
            ['nice', '-n', '5', 'bash', '-c', 'xcodebuild test -scheme A'],
        ):
            seen = self.install_recorder('xcodebuild')
            res = self.run_gate(argv)
            with self.subTest(e2e=argv):
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(json.loads(seen.read_text()),
                                 ['-parallel-testing-enabled', 'NO', 'test', '-scheme', 'A'])

    def test_xcrun_single_dash_sdk_and_toolchain_match_double_dash(self):
        for single, double, value in (
            ('-sdk', '--sdk', 'iphonesimulator'),
            ('-toolchain', '--toolchain', 'default'),
        ):
            single_cmd = ['xcrun', single, value, 'xcodebuild', 'test', '-scheme', 'A']
            double_cmd = ['xcrun', double, value, 'xcodebuild', 'test', '-scheme', 'A']
            got_single = self.module.cap_xcodebuild_test_command(single_cmd)
            got_double = self.module.cap_xcodebuild_test_command(double_cmd)
            with self.subTest(flag=single):
                self.assertEqual(
                    got_single,
                    ['xcrun', single, value, 'xcodebuild', '-parallel-testing-enabled', 'NO', 'test', '-scheme', 'A'],
                )
                self.assertEqual(got_single[2:], got_double[2:])

        for flag, value in (('-sdk', 'iphonesimulator'), ('-toolchain', 'default')):
            seen = self.install_recorder('xcrun')
            res = self.run_gate(['xcrun', flag, value, 'xcodebuild', 'test', '-scheme', 'A'])
            with self.subTest(e2e=flag):
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(
                    json.loads(seen.read_text()),
                    [flag, value, 'xcodebuild', '-parallel-testing-enabled', 'NO', 'test', '-scheme', 'A'],
                )

    def test_wrapped_non_heavy_commands_return_byte_for_byte_unchanged(self):
        cases = [
            ['timeout', '600', 'bash', '-c', 'bun run build'],
            ['timeout', '600', 'bash', '-c', 'echo bun test && echo xcodebuild test'],
            ['nice', 'bash', '-c', 'xcodebuild build -scheme A'],
            ['nice', '-n', '5', 'bash', '-c', 'xcodebuild archive -scheme A'],
            ['timeout', '600', 'echo', 'bash', '-c', 'bun run test'],
            ['timeout', '600', 'bash', '--', '-c', 'bun run test'],
            ['xcrun', '-sdk', 'iphonesimulator', 'xcodebuild', 'build', '-scheme', 'A'],
            ['xcrun', '-toolchain', 'default', 'xcodebuild', 'archive', '-scheme', 'A'],
            ['xcrun', '-sdk', 'iphonesimulator', 'simctl', 'boot', 'ABCD'],
            ['xcrun', '-sdk', 'iphonesimulator', '-find', 'xcodebuild', 'test'],
        ]
        with mock.patch.object(self.module, 'sample', side_effect=AssertionError('sensor sampled for non-test')):
            for argv in cases:
                with self.subTest(argv=argv):
                    self.assertEqual(self.module.cap_bun_test_command(argv), argv)
                    self.assertEqual(self.module.cap_xcodebuild_test_command(argv), argv)
                    self.assertFalse(self.module.full_suite(argv))

        self.install_timeout_shim()
        seen = self.install_recorder('bun')
        res = self.run_gate(['timeout', '600', 'bash', '-c', 'bun run build'])
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(json.loads(seen.read_text()), ['run', 'build'])

    def test_env_split_and_gtimeout_full_suite_lock_and_broken_quote(self):
        """#3633: env -S and gtimeout acquire the full-suite lock; negative paths skip it and broken quotes do not crash."""
        self.install_timeout_shim('gtimeout')
        seen = self.root / 'bun-suite-lock.json'
        shim = self.bindir / 'bun'
        shim.write_text(
            f'#!{sys.executable}\n'
            'import json, os, pathlib, sys\n'
            f'pathlib.Path({str(seen)!r}).write_text(json.dumps({{"argv": sys.argv[1:], '
            '"locked": bool(os.environ.get("HEAVY_GATE_FULL_SUITE_FD"))}))\n'
        )
        shim.chmod(0o755)

        for argv, expected_argv, expected_locked in (
            (['env', '-S', 'bun', 'run', 'test'], ['run', 'test', '--parallel=3'], True),
            (['env', '-S', 'bun run test'], ['run', 'test', '--parallel=3'], True),
            (['gtimeout', '600', 'bun', 'run', 'test'], ['run', 'test', '--parallel=3'], True),
            (['gtimeout', '-k', '5', '600', 'bun', 'run', 'test'], ['run', 'test', '--parallel=3'], True),
            (['gtimeout', '600', 'bun', 'test', 'src/a.test.ts'], ['test', '--parallel=3', 'src/a.test.ts'], False),
        ):
            seen.unlink(missing_ok=True)
            res = self.run_gate(argv)
            with self.subTest(argv=argv):
                self.assertEqual(res.returncode, 0, res.stderr)
                recorded = json.loads(seen.read_text())
                self.assertEqual(recorded['argv'], expected_argv)
                self.assertEqual(recorded['locked'], expected_locked)

        # Negative path: env -S 'echo bun test' takes no full-suite lock and runs unchanged.
        lock_file = self.root / '.cache/heavy-gate/full-suite.lock'
        lock_file.unlink(missing_ok=True)
        res = self.run_gate(['env', '-S', 'echo bun test'])
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), 'bun test')
        self.assertFalse(lock_file.exists())

        # Negative path: broken quote in env -S does not crash heavy-gate.py.
        broken = self.run_gate(['env', '-S', 'bun "run test'])
        self.assertNotIn('Traceback', broken.stderr)
        self.assertFalse(lock_file.exists())


if __name__ == '__main__':
    unittest.main()
