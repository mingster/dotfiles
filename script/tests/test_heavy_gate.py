#!/usr/bin/env python3
"""heavy-gate.py admits a weight above the host's slot count by taking every slot (#2812), and prints that count (#2941)."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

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


if __name__ == '__main__':
    unittest.main()
