"""Unit tests for memory pressure, swap, and free-percent gating/ranking in worker-placement.py
and full memory telemetry formatting in check-fleet-status.py (#3514).
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT_DIR = Path(__file__).resolve().parent.parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_DIR / filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


wp = _load('wp_memory_test', 'worker-placement.py')


class WorkerPlacementMemoryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='wp-mem-test-'))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.env_patch = mock.patch.dict(os.environ, {
            'WORKER_PLACEMENT_COUNT_WORKERS': '0',
            'WORKER_PLACEMENT_RECENT_FILE': str(self.tmp / 'recent.json'),
        })
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)

    def _write_sensor(self, body: str) -> Path:
        path = self.tmp / 'fleet-load.sh'
        path.write_text('#!/usr/bin/env bash\n' + body, encoding='utf-8')
        path.chmod(0o755)
        return path

    def _config(self, sensor: Path, hosts: list[str], extra_placement: dict | None = None) -> dict:
        placement = {'order': list(hosts), 'load_sensor': str(sensor)}
        if extra_placement:
            placement.update(extra_placement)
        return {
            'local_host': 'coord',
            'host_caps': {h: 4 for h in hosts},
            'host_load_ceilings': {h: 12 for h in hosts},
            'worker_placement': placement,
        }

    def test_read_loads_parses_full_and_legacy_sensor_lines(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "mini5 cores=10 load=2.1 2.0 1.8 bun=1.2.3 memfree=10.2 memtotal=32.0 swapused=22.1 mempct=46 fseventsd_mb=450\n"
            "miniu cores=8 load=1.0 0.9 0.8 bun=1.2.3 memfree=8.0 memtotal=15.0 swapused=0.5 mempct=65.5%\n"
            "legacy cores=8 load=0.5 0.4 0.3 memfree=16.0\n"
            "minimal cores=4 load=0.2 0.2 0.2\n"
            "dead unreachable\n"
            "EOF\n"
        )
        loads = wp.read_loads(sensor, timeout=10)

        mini5 = loads['mini5']
        self.assertEqual(mini5, (2.1, 10, 2.0, 10.2))
        load, cores, load5, memfree = mini5
        self.assertEqual((load, cores, load5, memfree), (2.1, 10, 2.0, 10.2))
        self.assertEqual(mini5.memtotal, 32.0)
        self.assertEqual(mini5.swapused, 22.1)
        self.assertEqual(mini5.mempct, 46.0)
        self.assertEqual(mini5.fseventsd_mb, 450.0)

        miniu = loads['miniu']
        self.assertEqual(miniu, (1.0, 8, 0.9, 8.0))
        self.assertEqual(miniu.memtotal, 15.0)
        self.assertEqual(miniu.swapused, 0.5)
        self.assertEqual(miniu.mempct, 65.5)

        legacy = loads['legacy']
        self.assertEqual(legacy, (0.5, 8, 0.4, 16.0))
        self.assertIsNone(legacy.memtotal)
        self.assertIsNone(legacy.swapused)
        self.assertIsNone(legacy.mempct)

        minimal = loads['minimal']
        self.assertEqual(minimal, (0.2, 4, 0.2, None))
        self.assertIsNone(minimal.memtotal)
        self.assertIsNone(minimal.swapused)
        self.assertIsNone(minimal.mempct)

        self.assertIsNone(loads['dead'])

    def test_load_sample_construction_unpacking_and_attributes(self):
        full = wp.LoadSample(2.1, 10, 2.0, 10.2, memtotal=32.0, swapused=22.1, mempct=46.0)
        self.assertIsInstance(full, tuple)
        self.assertEqual(len(full), 4)
        self.assertEqual(full, (2.1, 10, 2.0, 10.2))
        load, cores, load5, memfree = full
        self.assertEqual((load, cores, load5, memfree), (2.1, 10, 2.0, 10.2))
        self.assertEqual(full.memtotal, 32.0)
        self.assertEqual(full.swapused, 22.1)
        self.assertEqual(full.mempct, 46.0)
        self.assertEqual(wp.sample_memory(full), (10.2, 32.0, 22.1, 46.0))

        minimal = wp.LoadSample(0.5, 4, 0.4, None)
        self.assertEqual(minimal, (0.5, 4, 0.4, None))
        self.assertIsNone(minimal.memtotal)
        self.assertIsNone(minimal.swapused)
        self.assertIsNone(minimal.mempct)
        self.assertEqual(wp.sample_memory(minimal), (None, None, None, None))
        self.assertEqual(wp.sample_memory((0.5, 4, 0.4, 8.0)), (8.0, None, None, None))

    def test_read_loads_handles_invalid_and_missing_optional_memory_fields(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "host-na cores=8 load=0.5 0.4 0.3 memfree=na memtotal=bad swapused=unknown mempct=na fseventsd_mb=bad\n"
            "host-empty cores=8 load=0.6 0.5 0.4 memfree= memtotal=N/A swapused=- mempct=err% fseventsd_mb=\n"
            "host-bare cores=4 load=0.2 0.2 0.2\n"
            "EOF\n"
        )
        loads = wp.read_loads(sensor, timeout=10)
        for host, expected in (
            ('host-na', (0.5, 8, 0.4, None)),
            ('host-empty', (0.6, 8, 0.5, None)),
            ('host-bare', (0.2, 4, 0.2, None)),
        ):
            sample = loads[host]
            self.assertEqual(sample, expected)
            self.assertIsNone(sample.memtotal)
            self.assertIsNone(sample.swapused)
            self.assertIsNone(sample.mempct)
            self.assertIsNone(sample.fseventsd_mb)

        cfg = self._config(sensor, ['host-na', 'host-empty', 'host-bare'])
        result = wp.pick_host(cfg, None)
        self.assertTrue(result['ok'], result)

    def test_system_python3_help_and_load_sample_compat(self):
        system_python = Path('/usr/bin/python3')
        if not (system_python.is_file() and os.access(system_python, os.X_OK)):
            self.skipTest('/usr/bin/python3 not available')
        script = SCRIPT_DIR / 'worker-placement.py'
        help_proc = subprocess.run(
            [str(system_python), str(script), '--help'],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(help_proc.returncode, 0, help_proc.stderr)
        self.assertNotIn('TypeError', help_proc.stderr)

        probe = (
            'import importlib.util, pathlib; '
            'spec = importlib.util.spec_from_file_location("wp39", pathlib.Path(%r)); '
            'mod = importlib.util.module_from_spec(spec); '
            'spec.loader.exec_module(mod); '
            's = mod.LoadSample(1.5, 8, 1.2, 12.0, memtotal=32.0, swapused=1.0, mempct=65.0); '
            'a, b, c, d = s; '
            'assert (a, b, c, d) == (1.5, 8, 1.2, 12.0); '
            'assert (s.memtotal, s.swapused, s.mempct) == (32.0, 1.0, 65.0); '
            'assert mod.sample_memory(s) == (12.0, 32.0, 1.0, 65.0)'
        ) % str(script)
        probe_proc = subprocess.run(
            [str(system_python), '-c', probe],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(probe_proc.returncode, 0, probe_proc.stderr)

    def test_mempct_gating_skips_pressured_host(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "host-low cores=8 load=0.2 0.2 0.2 bun=1.2 memfree=16.0 memtotal=64.0 swapused=0.5 mempct=29\n"
            "host-edge cores=8 load=1.0 1.0 1.0 bun=1.2 memfree=16.0 memtotal=64.0 swapused=0.5 mempct=30\n"
            "EOF\n"
        )
        cfg = self._config(sensor, ['host-low', 'host-edge'])
        result = wp.pick_host(cfg, None)
        self.assertTrue(result['ok'], result)
        self.assertEqual(result['host'], 'host-edge')

    def test_busy_healthy_mac_and_lazy_swap_not_hard_skipped(self):
        # Busy healthy Mac (blueDevil during Playwright burst): mempct=42%, memfree=6.8, swap=3.0, fseventsd_mb=6
        sensor_busy = self._write_sensor(
            "cat <<'EOF'\n"
            "blueDevil cores=10 load=2.0 2.0 1.8 bun=1.2 memfree=6.8 memtotal=24.0 swapused=3.0 mempct=42 fseventsd_mb=6\n"
            "EOF\n"
        )
        cfg_busy = self._config(sensor_busy, ['blueDevil'])
        res_busy = wp.pick_host(cfg_busy, None)
        self.assertTrue(res_busy['ok'], res_busy)
        self.assertEqual(res_busy['host'], 'blueDevil')

        # Lazy macOS swap after recovery: mempct=85%, memfree=21.1, swap=8.5
        sensor_lazy = self._write_sensor(
            "cat <<'EOF'\n"
            "blueDevil cores=10 load=1.0 1.0 1.0 bun=1.2 memfree=21.1 memtotal=24.0 swapused=8.5 mempct=85 fseventsd_mb=6\n"
            "EOF\n"
        )
        cfg_lazy = self._config(sensor_lazy, ['blueDevil'])
        res_lazy = wp.pick_host(cfg_lazy, None)
        self.assertTrue(res_lazy['ok'], res_lazy)
        self.assertEqual(res_lazy['host'], 'blueDevil')

        # Cooler healthy Mac still wins over busy healthy Mac via soft ranking penalty.
        sensor_rank = self._write_sensor(
            "cat <<'EOF'\n"
            "blueDevil cores=10 load=1.0 1.0 1.0 bun=1.2 memfree=6.8 memtotal=24.0 swapused=3.0 mempct=42 fseventsd_mb=6\n"
            "coolMac cores=10 load=1.5 1.5 1.5 bun=1.2 memfree=20.0 memtotal=32.0 swapused=0.5 mempct=80 fseventsd_mb=6\n"
            "EOF\n"
        )
        cfg_rank = self._config(sensor_rank, ['blueDevil', 'coolMac'])
        self.assertEqual(wp.pick_host(cfg_rank, None)['host'], 'coolMac')

    def test_real_pressure_triggers_are_hard_skipped(self):
        # mempct=22% (< 30%), mempct=32% + swap=6.5, mempct=32% + memfree=3.5,
        # swap=12.5 (>= 12), active swap=8.5 at mempct=46%, fseventsd_mb=5000 (> 4096)
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "h-lowpct cores=8 load=0.5 0.5 0.5 memfree=8.0 memtotal=32.0 swapused=1.0 mempct=22 fseventsd_mb=6\n"
            "h-combo-swap cores=8 load=0.5 0.5 0.5 memfree=8.0 memtotal=32.0 swapused=6.5 mempct=32 fseventsd_mb=6\n"
            "h-combo-free cores=8 load=0.5 0.5 0.5 memfree=3.5 memtotal=32.0 swapused=1.0 mempct=32 fseventsd_mb=6\n"
            "h-hard-swap cores=8 load=0.5 0.5 0.5 memfree=20.0 memtotal=64.0 swapused=12.5 mempct=85 fseventsd_mb=6\n"
            "h-active-swap cores=8 load=0.5 0.5 0.5 memfree=10.0 memtotal=32.0 swapused=8.5 mempct=46 fseventsd_mb=6\n"
            "h-fseventsd cores=8 load=0.5 0.5 0.5 memfree=20.0 memtotal=64.0 swapused=1.0 mempct=85 fseventsd_mb=5000\n"
            "EOF\n"
        )
        hosts = ['h-lowpct', 'h-combo-swap', 'h-combo-free', 'h-hard-swap', 'h-active-swap', 'h-fseventsd']
        cfg = self._config(sensor, hosts)
        res = wp.pick_host(cfg, None)
        self.assertFalse(res['ok'], res)
        self.assertEqual(res['refusals']['h-lowpct'], 'memory(mempct=22%<30%)')
        self.assertEqual(res['refusals']['h-combo-swap'], 'memory(mempct=32%<35%,swapused=6.5GB>=6GB)')
        self.assertEqual(res['refusals']['h-combo-free'], 'memory(free=3.5GB)')
        self.assertEqual(res['refusals']['h-hard-swap'], 'memory(swapused=12.5GB>=12GB)')
        self.assertEqual(res['refusals']['h-active-swap'], 'memory(swapused=8.5GB>=8GB)')
        self.assertEqual(res['refusals']['h-fseventsd'], 'memory(fseventsd_mb=5000>4096)')

    def test_swapused_gating_skips_host_at_or_above_ceiling(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "mini5 cores=10 load=0.5 0.5 0.5 bun=1.2 memfree=14.0 memtotal=32.0 swapused=22.1 mempct=46\n"
            "host-swap-active cores=8 load=0.5 0.5 0.5 bun=1.2 memfree=20.0 memtotal=64.0 swapused=8.0 mempct=49\n"
            "host-swap-hard cores=8 load=0.5 0.5 0.5 bun=1.2 memfree=20.0 memtotal=64.0 swapused=12.0 mempct=80\n"
            "host-ok cores=8 load=1.0 1.0 1.0 bun=1.2 memfree=20.0 memtotal=64.0 swapused=8.5 mempct=85\n"
            "EOF\n"
        )
        cfg = self._config(sensor, ['mini5', 'host-swap-active', 'host-swap-hard', 'host-ok'])
        result = wp.pick_host(cfg, None)
        self.assertTrue(result['ok'], result)
        self.assertEqual(result['host'], 'host-ok')

    def test_miniu_healthy_small_ram_host_is_eligible(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "miniu cores=8 load=1.0 1.0 1.0 bun=1.2 memfree=8.0 memtotal=15.0 swapused=0.5 mempct=65\n"
            "EOF\n"
        )
        cfg = self._config(sensor, ['miniu'])
        result = wp.pick_host(cfg, None)
        self.assertTrue(result['ok'], result)
        self.assertEqual(result['host'], 'miniu')

    def test_custom_thresholds_override_defaults(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "host-a cores=8 load=0.5 0.5 0.5 bun=1.2 memfree=5.0 memtotal=16.0 swapused=9.0 mempct=40\n"
            "EOF\n"
        )
        cfg = self._config(sensor, ['host-a'], extra_placement={
            'min_mempct': 35,
            'max_swap_gb': 10.0,
            'min_free_gb': 4.0,
        })
        self.assertTrue(wp.pick_host(cfg, None)['ok'])

        cfg_strict_free = self._config(sensor, ['host-a'], extra_placement={
            'min_mempct': 35,
            'max_swap_gb': 10.0,
            'min_free_gb': 6.0,
        })
        refused = wp.pick_host(cfg_strict_free, None)
        self.assertFalse(refused['ok'])
        self.assertIn('free=5.0GB', refused['refusals']['host-a'])

        cfg_disable_pct = self._config(sensor, ['host-a'], extra_placement={
            'min_mempct': 0,
            'max_swap_gb': 10.0,
        })
        self.assertTrue(wp.pick_host(cfg_disable_pct, None)['ok'])

    def test_ranking_prefers_healthier_memory_headroom(self):
        # Soft-pressure host (mempct=55, swapused=5.0) loses to healthier host even with slightly higher CPU load.
        sensor_warn = self._write_sensor(
            "cat <<'EOF'\n"
            "host-warn cores=8 load=0.8 0.8 0.8 bun=1.2 memfree=10.0 memtotal=32.0 swapused=5.0 mempct=55\n"
            "host-clean cores=8 load=1.2 1.2 1.2 bun=1.2 memfree=24.0 memtotal=64.0 swapused=0.0 mempct=80\n"
            "EOF\n"
        )
        cfg_warn = self._config(sensor_warn, ['host-warn', 'host-clean'])
        self.assertEqual(wp.pick_host(cfg_warn, None)['host'], 'host-clean')

        # Equal load and healthy band: higher mempct and lower swapused win.
        sensor_tie = self._write_sensor(
            "cat <<'EOF'\n"
            "host-a cores=8 load=1.0 1.0 1.0 bun=1.2 memfree=20.0 memtotal=64.0 swapused=2.0 mempct=70\n"
            "host-b cores=8 load=1.0 1.0 1.0 bun=1.2 memfree=12.0 memtotal=16.0 swapused=0.0 mempct=78\n"
            "EOF\n"
        )
        cfg_tie = self._config(sensor_tie, ['host-a', 'host-b'])
        self.assertEqual(wp.pick_host(cfg_tie, None)['host'], 'host-b')

    def test_legacy_sensor_compatibility_without_optional_fields(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "host-a cores=8 load=0.5 0.5 0.5 memfree=12.0\n"
            "host-b cores=8 load=1.5 1.5 1.5 memfree=24.0\n"
            "EOF\n"
        )
        cfg = self._config(sensor, ['host-a', 'host-b'])
        result = wp.pick_host(cfg, None)
        self.assertTrue(result['ok'], result)
        self.assertEqual(result['host'], 'host-a')

        # Legacy memfree gate still blocks hosts below min_free_gb.
        sensor_low = self._write_sensor(
            "cat <<'EOF'\n"
            "host-a cores=8 load=0.5 0.5 0.5 memfree=2.5\n"
            "EOF\n"
        )
        cfg_low = self._config(sensor_low, ['host-a'])
        refused = wp.pick_host(cfg_low, None)
        self.assertFalse(refused['ok'])
        self.assertIn('memory pressure', refused['reason'])
        self.assertEqual(refused['refusals']['host-a'], 'memory(free=2.5GB)')

    def test_all_hosts_memory_pressured_refuses_with_exact_reason(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "mini5 cores=10 load=0.5 0.5 0.5 bun=1.2 memfree=10.2 memtotal=32.0 swapused=22.1 mempct=22\n"
            "host-b cores=8 load=0.5 0.5 0.5 bun=1.2 memfree=3.0 memtotal=16.0 swapused=9.5 mempct=45\n"
            "EOF\n"
        )
        cfg = self._config(sensor, ['mini5', 'host-b'])
        result = wp.pick_host(cfg, None)
        self.assertFalse(result['ok'])
        self.assertEqual(result['reason'], 'all eligible hosts under memory pressure (free,mempct,swapused)')
        self.assertEqual(result['refusals']['mini5'], 'memory(mempct=22%<30%,swapused=22.1GB>=12GB)')
        self.assertEqual(result['refusals']['host-b'], 'memory(free=3.0GB,swapused=9.5GB>=8GB)')
        line = wp.format_line(result)
        self.assertIn('all eligible hosts under memory pressure', line)
        self.assertIn('mini5=memory(mempct=22%<30%,swapused=22.1GB>=12GB)', line)
        self.assertIn('host-b=memory(free=3.0GB,swapused=9.5GB>=8GB)', line)

    def test_check_host_refuses_pressured_host_but_allows_force_host(self):
        sensor = self._write_sensor(
            "cat <<'EOF'\n"
            "mini5 cores=10 load=0.5 0.5 0.5 bun=1.2 memfree=10.2 memtotal=32.0 swapused=22.1 mempct=46\n"
            "EOF\n"
        )
        cfg = self._config(sensor, ['mini5'])
        result = wp.check_host(cfg, 'mini5', None)
        self.assertFalse(result['ok'])
        self.assertEqual(result['reason'], 'memory(swapused=22.1GB>=12GB)')
        # Not marked heavy_rule/ios_release_rule/over_double, so --force-host lifts it.
        self.assertFalse(result.get('heavy_rule'))
        self.assertFalse(result.get('ios_release_rule'))
        self.assertFalse(result.get('over_double'))
        self.assertIn('memory(swapused=22.1GB>=12GB)', wp.format_check_line(result))


class CheckFleetStatusMemoryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cfs = _load('cfs_memory_test', 'check-fleet-status.py')

    def test_sensor_row_construction_unpacking_and_attributes(self):
        full = self.cfs.SensorRow(10, 2.1, 10.2, memtotal=32.0, swapused=22.1, mempct=46.0)
        self.assertIsInstance(full, tuple)
        self.assertEqual(full, (10, 2.1, 10.2))
        cores, load, memfree = full
        self.assertEqual((cores, load, memfree), (10, 2.1, 10.2))
        self.assertEqual(full.memtotal, 32.0)
        self.assertEqual(full.swapused, 22.1)
        self.assertEqual(full.mempct, 46.0)

        minimal = self.cfs.SensorRow(4, 0.5)
        self.assertEqual(minimal, (4, 0.5, None))
        self.assertIsNone(minimal.memtotal)
        self.assertIsNone(minimal.swapused)
        self.assertIsNone(minimal.mempct)

    def test_sensor_rows_handles_invalid_and_missing_optional_memory_fields(self):
        cfs = self.cfs
        sensor = (
            'host-na cores=8 load=0.5 0.4 0.3 memfree=na memtotal=bad swapused=unknown mempct=na\n'
            'host-empty cores=8 load=0.6 0.5 0.4 memfree= memtotal=N/A swapused=- mempct=err%\n'
            'host-dots cores=8 load=0.7 0.6 0.5 memfree=1.2.3 memtotal=1.2.3 swapused=1.2.3 mempct=1.2.3%\n'
            'host-bare cores=4 load=0.2 0.2 0.2\n'
            'host-dead unreachable\n'
        )
        old_run = cfs.run
        cfs.run = lambda cmd, timeout=15: sensor
        try:
            with mock.patch.dict(os.environ, {'FLEET_LOAD_SCRIPT': __file__}):
                rows = cfs.sensor_rows()
        finally:
            cfs.run = old_run
        for host, expected in (
            ('host-na', (8, 0.5, None)),
            ('host-empty', (8, 0.6, None)),
            ('host-dots', (8, 0.7, None)),
            ('host-bare', (4, 0.2, None)),
        ):
            row = rows[host]
            self.assertEqual(row, expected)
            self.assertIsNone(row.memtotal)
            self.assertIsNone(row.swapused)
            self.assertIsNone(row.mempct)
        self.assertIsNone(rows['host-dead'])

        local = cfs.socket.gethostname().split('.')[0]
        malformed = f'{local} cores=8 load=0.5 0.4 0.3 memfree=1.2.3 memtotal=bad swapused=1.2.3 mempct=1.2.3%\n'
        _, code, out = self._run_status(malformed, '--json')
        self.assertEqual(code, 0, out)
        status = json.loads(out)[0]
        self.assertIsNone(status['memfree'])
        self.assertIsNone(status['memtotal'])
        self.assertIsNone(status['swapused'])
        self.assertIsNone(status['mempct'])
        self.assertEqual(status['mem_flags'], [])

    def test_system_python3_help_and_sensor_row_compat(self):
        system_python = Path('/usr/bin/python3')
        if not (system_python.is_file() and os.access(system_python, os.X_OK)):
            self.skipTest('/usr/bin/python3 not available')
        script = SCRIPT_DIR / 'check-fleet-status.py'
        help_proc = subprocess.run(
            [str(system_python), str(script), '--help'],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(help_proc.returncode, 0, help_proc.stderr)
        self.assertNotIn('TypeError', help_proc.stderr)

        probe = (
            'import importlib.util, pathlib; '
            'spec = importlib.util.spec_from_file_location("cfs39", pathlib.Path(%r)); '
            'mod = importlib.util.module_from_spec(spec); '
            'spec.loader.exec_module(mod); '
            'r = mod.SensorRow(8, 1.5, 12.0, memtotal=32.0, swapused=1.0, mempct=65.0); '
            'a, b, c = r; '
            'assert (a, b, c) == (8, 1.5, 12.0); '
            'assert (r.memtotal, r.swapused, r.mempct) == (32.0, 1.0, 65.0)'
        ) % str(script)
        probe_proc = subprocess.run(
            [str(system_python), '-c', probe],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(probe_proc.returncode, 0, probe_proc.stderr)

    def _run_status(self, sensor_output: str, *argv: str):
        cfs = self.cfs
        host = cfs.socket.gethostname().split('.')[0]

        def fake_run(cmd, timeout=15):
            if cmd[0] == 'bash':
                return sensor_output
            if cmd[0] == 'memory_pressure':
                return 'System-wide memory free percentage: 42%\n'
            if cmd[1:3] == ['environment', 'list']:
                return json.dumps({'result': {'environments': []}})
            if cmd[1:3] == ['orchestration', 'worker-list']:
                return json.dumps({'result': {'workers': []}})
            raise AssertionError(cmd)

        old_run = cfs.run
        cfs.run = fake_run
        out = io.StringIO()
        try:
            with mock.patch.dict(os.environ, {'FLEET_LOAD_SCRIPT': __file__}), contextlib.redirect_stdout(out):
                code = cfs.main(list(argv))
        finally:
            cfs.run = old_run
        return host, code, out.getvalue()

    def test_renders_full_memory_telemetry_and_flags(self):
        host = self.cfs.socket.gethostname().split('.')[0]
        sensor = (
            f'{host} cores=10 load=2.10 2.0 1.8 bun=1.2 memfree=10.2 memtotal=32.0 swapused=22.1 mempct=22\n'
        )
        _, code, out = self._run_status(sensor)
        self.assertEqual(code, 0, out)
        self.assertIn('mem=10.2/32.0GB free (22%) swap=22.1GB [LOW_MEM,HIGH_SWAP]', out)

        _, code_json, out_json = self._run_status(sensor, '--json')
        self.assertEqual(code_json, 0)
        row = json.loads(out_json)[0]
        self.assertEqual(row['memfree'], 10.2)
        self.assertEqual(row['memtotal'], 32.0)
        self.assertEqual(row['swapused'], 22.1)
        self.assertEqual(row['mempct'], 22.0)
        self.assertEqual(row['mem_flags'], ['LOW_MEM', 'HIGH_SWAP'])

        # 46% free with 22.1 GB swap flags HIGH_SWAP only (no LOW_MEM under calibrated limits).
        swap_only = (
            f'{host} cores=10 load=2.10 2.0 1.8 bun=1.2 memfree=10.2 memtotal=32.0 swapused=22.1 mempct=46\n'
        )
        _, code_so, out_so = self._run_status(swap_only)
        self.assertEqual(code_so, 0, out_so)
        self.assertIn('mem=10.2/32.0GB free (46%) swap=22.1GB [HIGH_SWAP]', out_so)

    def test_healthy_host_has_no_pressure_flags(self):
        host = self.cfs.socket.gethostname().split('.')[0]
        for sensor, expected in (
            (
                f'{host} cores=8 load=1.00 1.0 1.0 bun=1.2 memfree=8.0 memtotal=15.0 swapused=0.5 mempct=65\n',
                'mem=8.0/15.0GB free (65%) swap=0.5GB',
            ),
            (
                f'{host} cores=10 load=2.00 2.0 1.8 bun=1.2 memfree=6.8 memtotal=24.0 swapused=3.0 mempct=42\n',
                'mem=6.8/24.0GB free (42%) swap=3.0GB',
            ),
            (
                f'{host} cores=10 load=1.00 1.0 1.0 bun=1.2 memfree=21.1 memtotal=24.0 swapused=8.5 mempct=85\n',
                'mem=21.1/24.0GB free (85%) swap=8.5GB',
            ),
        ):
            _, code, out = self._run_status(sensor)
            self.assertEqual(code, 0, out)
            self.assertIn(expected, out)
            self.assertNotIn('LOW_MEM', out)
            self.assertNotIn('HIGH_SWAP', out)

    def test_single_flag_low_mem_or_high_swap(self):
        host = self.cfs.socket.gethostname().split('.')[0]
        low_mem = f'{host} cores=8 load=1.0 1.0 1.0 memfree=12.0 memtotal=32.0 swapused=1.0 mempct=22\n'
        _, _, out_low = self._run_status(low_mem)
        self.assertIn('[LOW_MEM]', out_low)

        combo_swap = f'{host} cores=8 load=1.0 1.0 1.0 memfree=12.0 memtotal=32.0 swapused=6.0 mempct=32\n'
        _, _, out_combo_swap = self._run_status(combo_swap)
        self.assertIn('[LOW_MEM]', out_combo_swap)

        combo_free = f'{host} cores=8 load=1.0 1.0 1.0 memfree=3.5 memtotal=32.0 swapused=1.0 mempct=32\n'
        _, _, out_combo_free = self._run_status(combo_free)
        self.assertIn('[LOW_MEM]', out_combo_free)

        # 49% free with 1 GB swap and 62% free with 8 GB swap are healthy (no flags).
        for ok_line in (
            f'{host} cores=8 load=1.0 1.0 1.0 memfree=12.0 memtotal=32.0 swapused=1.0 mempct=49\n',
            f'{host} cores=8 load=1.0 1.0 1.0 memfree=20.0 memtotal=64.0 swapused=8.0 mempct=62\n',
        ):
            _, _, out_ok = self._run_status(ok_line)
            self.assertNotIn('[', out_ok)

        hard_swap = f'{host} cores=8 load=1.0 1.0 1.0 memfree=20.0 memtotal=64.0 swapused=12.0 mempct=62\n'
        _, _, out_hard_swap = self._run_status(hard_swap)
        self.assertIn('[HIGH_SWAP]', out_hard_swap)

        active_swap = f'{host} cores=8 load=1.0 1.0 1.0 memfree=12.0 memtotal=32.0 swapused=8.0 mempct=46\n'
        _, _, out_active_swap = self._run_status(active_swap)
        self.assertIn('[HIGH_SWAP]', out_active_swap)

    def test_legacy_sensor_line_stays_backward_compatible(self):
        host = self.cfs.socket.gethostname().split('.')[0]
        sensor = f'{host} cores=8 load=2.50 2 2 memfree=6.0\n'
        _, code, out = self._run_status(sensor)
        self.assertEqual(code, 0, out)
        self.assertIn('load=2.50/8c mem=6.0GB free', out)
        self.assertNotIn('swap=', out)
        self.assertNotIn('[', out)


if __name__ == '__main__':
    unittest.main()
