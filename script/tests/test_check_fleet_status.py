"""check-fleet-status.py with stubbed orca and sensor output. No real fleet calls."""
import contextlib
import importlib.util
import io
import json
import os
import time
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location(
    "cfs", os.path.join(os.path.dirname(__file__), "..", "check-fleet-status.py")
)
cfs = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cfs)

NOW = time.time() * 1000


def worker(n, terminal=None):
    return {"dispatchId": f"ctx_{n}", "terminal": terminal or f"term_{n}", "host": "local",
            "liveness": "live", "outcome": "in_progress", "workspace": f"x::/w/ws{n}"}


def term(last_min_ago, agent="claude", preview="", connected=True, title="t"):
    return {"terminal": {"agentIdentity": agent, "connected": connected, "preview": preview,
                         "lastOutputAt": NOW - last_min_ago * 60000, "title": title}}


class Fleet:
    """Routes orca calls to canned answers keyed on the command words."""

    def __init__(self, workers, terminals, envs=(), sensor=""):
        self.workers, self.terminals, self.envs, self.sensor = workers, terminals, envs, sensor

    def run(self, cmd, timeout=15):
        if cmd[0] == "bash":
            return self.sensor
        if cmd[0] == "memory_pressure":
            return "System-wide memory free percentage: 42%\n"
        env = cmd[cmd.index("--environment") + 1] if "--environment" in cmd else "local"
        if cmd[1:3] == ["environment", "list"]:
            return json.dumps({"result": {"environments": [{"id": e, "name": e} for e in self.envs]}})
        if cmd[1:3] == ["orchestration", "worker-list"]:
            if self.workers.get(env) is None:
                return None
            return json.dumps({"result": {"workers": self.workers[env]}})
        if cmd[1:3] == ["terminal", "show"]:
            t = self.terminals.get(cmd[cmd.index("--terminal") + 1])
            return json.dumps({"result": t}) if t else None
        raise AssertionError(cmd)


def run_main(fleet, *argv):
    cfs.run = fleet.run
    out = io.StringIO()
    with mock.patch.dict(os.environ, {"FLEET_LOAD_SCRIPT": __file__}), contextlib.redirect_stdout(out):
        code = cfs.main(list(argv))
    return code, out.getvalue()


class CheckFleetStatus(unittest.TestCase):
    def setUp(self):
        self.host = cfs.socket.gethostname().split(".")[0]

    def test_all_real_exits_zero(self):
        f = Fleet({"local": [worker(1), worker(2)]},
                  {"term_1": term(1), "term_2": term(60, preview="esc to interrupt")})
        code, out = run_main(f)
        self.assertEqual(code, 0, out)
        self.assertIn("reported=2 real=2", out)
        self.assertIn("mem=42% free", out)

    def test_idle_and_gone_listed_with_dispatch_and_title(self):
        f = Fleet({"local": [worker(1), worker(2), worker(3)]},
                  {"term_1": term(30, title="idle one"), "term_2": term(1, agent=None, title="no agent")})
        code, out = run_main(f)
        self.assertEqual(code, 1)
        self.assertIn("reported=3 real=0", out)
        self.assertIn("reported active, actually idle: ctx_1 idle one", out)
        self.assertIn("reported active, actually gone: ctx_2 no agent", out)
        self.assertIn("reported active, actually gone: ctx_3", out)

    def test_window_is_configurable(self):
        f = Fleet({"local": [worker(1)]}, {"term_1": term(30)})
        self.assertEqual(run_main(f)[0], 1)
        self.assertEqual(run_main(f, "--window-minutes", "45")[0], 0)

    def test_unreachable_environment_is_named(self):
        f = Fleet({"local": [], "envB": None}, {}, envs=["envB"])
        code, out = run_main(f)
        self.assertEqual(code, 1)
        self.assertIn("envB: UNREACHABLE", out)

    def test_sensor_unreachable_and_load(self):
        sensor = f"{self.host} cores=8 load=2.50 2 2 memfree=6.0\nhostB cores=4 load=1 1 1\n"
        f = Fleet({"local": []}, {}, sensor=sensor)
        code, out = run_main(f)
        self.assertEqual(code, 0)
        self.assertIn("load=2.50/8c mem=6.0GB free", out)
        f2 = Fleet({"local": []}, {}, sensor=f"{self.host} unreachable\n")
        code, out = run_main(f2)
        self.assertEqual(code, 1)
        self.assertIn(f"{self.host}: UNREACHABLE", out)

    def test_count_prints_only_the_really_active_workers(self):
        f = Fleet({"local": [worker(1), worker(2), worker(3)]},
                  {"term_1": term(1), "term_2": term(30), "term_3": term(1, agent=None)})
        code, out = run_main(f, "--count")
        self.assertEqual((code, out), (0, "1\n"))

    def test_count_adds_every_host(self):
        f = Fleet({"local": [worker(1)], "envB": [worker(2)]}, {"term_1": term(1), "term_2": term(1)}, envs=["envB"])
        self.assertEqual(run_main(f, "--count"), (0, "2\n"))

    def test_count_with_an_unreadable_host_exits_one_and_names_it(self):
        f = Fleet({"local": [worker(1)], "envB": None}, {"term_1": term(1)}, envs=["envB"])
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            code, out = run_main(f, "--count")
        self.assertEqual((code, out), (1, "1\n"))
        self.assertIn("unreachable: envB", err.getvalue())

    def test_count_ignores_a_failed_load_probe(self):
        f = Fleet({"local": [worker(1)]}, {"term_1": term(1)}, sensor=f"{self.host} unreachable\n")
        self.assertEqual(run_main(f, "--count"), (0, "1\n"))

    def test_help_prints_usage_and_what_is_checked_on_stdout_and_exits_zero(self):
        def no_orca(cmd, timeout=15):
            raise AssertionError(cmd)

        cfs.run = no_orca
        for flag in ("-h", "--help"):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = cfs.main([flag])
            self.assertEqual(code, 0, flag)
            self.assertIn("Usage: check-fleet-status.py [--window-minutes N] [--json | --count]", out.getvalue())
            self.assertIn("each worker Orca reports", out.getvalue())
            self.assertEqual(err.getvalue(), "", flag)

    def test_bad_usage_prints_usage_on_stderr_and_exits_two(self):
        for args in (["--nope"], ["--window-minutes"], ["--window-minutes", "x"]):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = cfs.main(args)
            self.assertEqual(code, 2, args)
            self.assertIn("Usage: check-fleet-status.py", err.getvalue(), args)
            self.assertEqual(out.getvalue(), "", args)

    def test_memory_flags_match_health_check_limits(self):
        # Busy healthy Mac (42% free, 3 GB swap) and lazy macOS swap (85% free, 8.5 GB swap): no flags.
        self.assertEqual(cfs.memory_flags(42.0, 3.0, 6.8), [])
        self.assertEqual(cfs.memory_flags(85.0, 8.5, 21.1), [])
        # Under 35% without swap >= 6 GB or free < 4 GB: no flag.
        self.assertEqual(cfs.memory_flags(32.0, 5.9, 4.0), [])
        # Swap >= 8 GB at 50% free: no flag.
        self.assertEqual(cfs.memory_flags(50.0, 8.5, 10.0), [])
        # Under 25% free: LOW_MEM.
        self.assertEqual(cfs.memory_flags(22.0, 1.0, 8.0), ["LOW_MEM"])
        # Under 35% with swap >= 6 GB or free < 4 GB: LOW_MEM.
        self.assertEqual(cfs.memory_flags(32.0, 6.0, 8.0), ["LOW_MEM"])
        self.assertEqual(cfs.memory_flags(32.0, 2.0, 3.5), ["LOW_MEM"])
        # Swap >= 12 GB regardless of mempct: HIGH_SWAP.
        self.assertEqual(cfs.memory_flags(85.0, 12.0, 20.0), ["HIGH_SWAP"])
        self.assertEqual(cfs.memory_flags(None, 12.5, None), ["HIGH_SWAP"])
        # Swap >= 8 GB with under 50% free: HIGH_SWAP.
        self.assertEqual(cfs.memory_flags(46.0, 8.0, 10.0), ["HIGH_SWAP"])
        # Both LOW_MEM and HIGH_SWAP.
        self.assertEqual(cfs.memory_flags(22.0, 12.5, 8.0), ["LOW_MEM", "HIGH_SWAP"])
        self.assertEqual(cfs.memory_flags(32.0, 8.5, 8.0), ["LOW_MEM", "HIGH_SWAP"])

    def test_busy_and_lazy_swap_hosts_have_no_flags_in_output(self):
        busy = f"{self.host} cores=10 load=2.0 2.0 1.8 memfree=6.8 memtotal=24.0 swapused=3.0 mempct=42\n"
        code, out = run_main(Fleet({"local": []}, {}, sensor=busy))
        self.assertEqual(code, 0, out)
        self.assertIn("mem=6.8/24.0GB free (42%) swap=3.0GB", out)
        self.assertNotIn("LOW_MEM", out)
        self.assertNotIn("HIGH_SWAP", out)

        lazy = f"{self.host} cores=10 load=1.0 1.0 1.0 memfree=21.1 memtotal=24.0 swapused=8.5 mempct=85\n"
        code, out = run_main(Fleet({"local": []}, {}, sensor=lazy))
        self.assertEqual(code, 0, out)
        self.assertIn("mem=21.1/24.0GB free (85%) swap=8.5GB", out)
        self.assertNotIn("LOW_MEM", out)
        self.assertNotIn("HIGH_SWAP", out)

        combined_free = f"{self.host} cores=10 load=1.0 1.0 1.0 memfree=3.5 memtotal=24.0 swapused=1.0 mempct=32\n"
        code, out = run_main(Fleet({"local": []}, {}, sensor=combined_free))
        self.assertEqual(code, 0, out)
        self.assertIn("[LOW_MEM]", out)

    def test_malformed_dotted_readings_count_as_missing_without_crashing(self):
        sensor = (
            f"{self.host} cores=8 load=1.0 1.0 1.0 memfree=1.2.3 memtotal=1.2.3 swapused=1.2.3 mempct=1.2.3%\n"
            "badload cores=8 load=1.2.3 1.0 1.0 memfree=8.0\n"
        )
        code, out = run_main(Fleet({"local": []}, {}, sensor=sensor), "--json")
        self.assertEqual(code, 0, out)
        row = json.loads(out)[0]
        self.assertIsNone(row["memfree"])
        self.assertIsNone(row["memtotal"])
        self.assertIsNone(row["swapused"])
        self.assertIsNone(row["mempct"])
        self.assertEqual(row["mem_flags"], [])
        self.assertIsNone(cfs._opt_float(cfs.re.compile(r"x=(?P<v>[0-9.]+)"), "x=1.2.3", "v"))


if __name__ == "__main__":
    unittest.main()
