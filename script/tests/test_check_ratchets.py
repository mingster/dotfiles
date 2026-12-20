"""Offline unit tests for script/check-ratchets.py and .agents/ratchets.json (#2773)."""
from __future__ import annotations

import ast
import datetime as dt
from decimal import Decimal
import importlib.util
import io
import json
import pathlib
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "script" / "check-ratchets.py"
RATCHETS_FILE = ROOT / ".agents" / "ratchets.json"


def _load_module():
    spec = importlib.util.spec_from_file_location("check_ratchets", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _make_daily_series(start_date: str, days: int, value: float | int) -> list[dict]:
    start = dt.date.fromisoformat(start_date)
    return [
        {"date": (start + dt.timedelta(days=offset)).isoformat(), "value": value}
        for offset in range(days)
    ]


class CheckRatchetsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.mod = _load_module()

    def _run_cli(self, *args: str) -> tuple[int, str, str]:
        out = io.StringIO()
        err = io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = self.mod.main(list(args))
        return rc, out.getvalue(), err.getvalue()

    def _write_json(self, path: pathlib.Path, payload: object) -> pathlib.Path:
        path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        return path

    def test_stdlib_only_no_network_imports(self) -> None:
        tree = ast.parse(SCRIPT.read_text(encoding="utf-8"))
        forbidden = {"urllib", "http", "socket", "ssl", "ftplib", "requests", "httpx", "subprocess"}
        stdlib = set(sys.stdlib_module_names) | {"__future__"}
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    top = alias.name.split(".")[0]
                    self.assertIn(top, stdlib, f"non-stdlib import {top}")
                    self.assertNotIn(top, forbidden, f"forbidden import {top}")
            elif isinstance(node, ast.ImportFrom) and node.module:
                top = node.module.split(".")[0]
                self.assertIn(top, stdlib, f"non-stdlib import {top}")
                self.assertNotIn(top, forbidden, f"forbidden import {top}")

    def test_repo_ratchets_check_passes_offline(self) -> None:
        rc, out, err = self._run_cli("--check", "--root", str(ROOT))
        self.assertEqual(rc, 0, msg=f"stdout={out}\nstderr={err}")
        self.assertIn("check-ratchets: PASS", out)
        self.assertIn("PASS max_role_words:", out)
        self.assertIn("PASS max_agent_guide_bytes:", out)
        self.assertIn("PASS script_lines_fleet_watch_py:", out)
        self.assertIn("SKIP ci_shellcheck_p95_seconds:", out)

    def test_check_metrics_fixture_pass_and_breach(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            ratchets = self._write_json(tmp / "ratchets.json", {
                "version": 1,
                "ratchets": {
                    "ci_shellcheck_p95_seconds": {"ceiling": 30, "unit": "seconds", "source": "ci"},
                    "max_role_words": {"ceiling": 800, "unit": "words", "source": "local", "kind": "max_role_words"},
                },
            })
            passing = self._write_json(tmp / "pass.json", {
                "metrics": {"ci_shellcheck_p95_seconds": 30, "max_role_words": 762},
            })
            rc, out, err = self._run_cli("--check", "--ratchets", str(ratchets), "--metrics-json", str(passing))
            self.assertEqual(rc, 0, msg=err)
            self.assertIn("PASS ci_shellcheck_p95_seconds: measured=30 ceiling=30 seconds", out)
            self.assertIn("PASS max_role_words: measured=762 ceiling=800 words", out)

            breaching = self._write_json(tmp / "breach.json", {
                "metrics": {"ci_shellcheck_p95_seconds": 34.5, "max_role_words": 762},
            })
            rc, out, err = self._run_cli("--check", "--ratchets", str(ratchets), "--metrics-json", str(breaching))
            self.assertEqual(rc, 1, msg=err)
            self.assertIn("BREACH ci_shellcheck_p95_seconds: measured=34.5 ceiling=30 seconds", out)
            self.assertIn("check-ratchets: FAIL (1/2 breached", out)

    def test_check_fail_closed_on_missing_and_malformed_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            missing = tmp / "does-not-exist.json"
            rc, _out, err = self._run_cli("--check", "--ratchets", str(missing))
            self.assertEqual(rc, 2)
            self.assertIn("cannot read ratchets file", err)

            bad_json = tmp / "bad.json"
            bad_json.write_text("{not valid json", encoding="utf-8")
            rc, _out, err = self._run_cli("--check", "--ratchets", str(bad_json))
            self.assertEqual(rc, 2)
            self.assertIn("invalid JSON", err)

            dup_key = tmp / "dup.json"
            dup_key.write_text(
                '{"version": 1, "ratchets": {"a": {"ceiling": 10, "source": "ci"}, "a": {"ceiling": 5, "source": "ci"}}}',
                encoding="utf-8",
            )
            rc, _out, err = self._run_cli("--check", "--ratchets", str(dup_key))
            self.assertEqual(rc, 2)
            self.assertIn("duplicate JSON key", err)

            nan_json = tmp / "nan.json"
            nan_json.write_text(
                '{"version": 1, "ratchets": {"a": {"ceiling": NaN, "source": "ci"}}}',
                encoding="utf-8",
            )
            rc, _out, err = self._run_cli("--check", "--ratchets", str(nan_json))
            self.assertEqual(rc, 2)
            self.assertIn("disallowed JSON constant", err)

            valid_ratchets = self._write_json(tmp / "ratchets.json", {
                "version": 1,
                "ratchets": {"ci_shellcheck_p95_seconds": {"ceiling": 30, "unit": "seconds", "source": "ci"}},
            })
            rc, _out, err = self._run_cli("--check", "--ratchets", str(valid_ratchets), "--metrics-json", str(missing))
            self.assertEqual(rc, 2)
            self.assertIn("cannot read metrics JSON", err)

            bad_metrics = tmp / "bad-metrics.json"
            bad_metrics.write_text('{"metrics": {"ci_shellcheck_p95_seconds": "fast"}}', encoding="utf-8")
            rc, _out, err = self._run_cli("--check", "--ratchets", str(valid_ratchets), "--metrics-json", str(bad_metrics))
            self.assertEqual(rc, 2)
            self.assertIn("expected finite non-negative number", err)

            bool_metrics = self._write_json(tmp / "bool-metrics.json", {
                "metrics": {"ci_shellcheck_p95_seconds": True},
            })
            rc, _out, err = self._run_cli("--check", "--ratchets", str(valid_ratchets), "--metrics-json", str(bool_metrics))
            self.assertEqual(rc, 2)

            empty_metrics = self._write_json(tmp / "empty-metrics.json", {"metrics": {}})
            rc, _out, err = self._run_cli("--check", "--ratchets", str(valid_ratchets), "--metrics-json", str(empty_metrics))
            self.assertEqual(rc, 2)

            unmatched_metrics = self._write_json(tmp / "unmatched-metrics.json", {"metrics": {"other": 1}})
            rc, _out, err = self._run_cli("--check", "--ratchets", str(valid_ratchets), "--metrics-json", str(unmatched_metrics))
            self.assertEqual(rc, 2)
            self.assertIn("matched zero configured ratchets", err)

    def test_propose_tighten_and_write_over_14_continuous_days(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            ratchets = self._write_json(tmp / "ratchets.json", {
                "version": 1,
                "ratchets": {
                    "ci_shellcheck_p95_seconds": {"ceiling": 100, "unit": "seconds", "source": "ci"},
                    "ci_slowest_test_file_seconds": {"ceiling": 200, "unit": "seconds", "source": "ci"},
                    "ci_fractional_seconds": {"ceiling": 2.0, "unit": "seconds", "source": "ci"},
                },
            })
            series_sc = _make_daily_series("2026-12-01", 14, 70)
            series_sc[-1]["value"] = 75
            series_slow = _make_daily_series("2026-12-01", 14, 150)
            series_slow[5]["value"] = 161  # only 19.5% below 200, must not tighten
            series_frac = _make_daily_series("2026-12-01", 14, 1.5)

            history = self._write_json(tmp / "history.json", {
                "metrics": {
                    "ci_shellcheck_p95_seconds": series_sc,
                    "ci_slowest_test_file_seconds": series_slow,
                    "ci_fractional_seconds": series_frac,
                },
            })

            # Dry-run without --write must not mutate ratchets file.
            before_text = ratchets.read_text(encoding="utf-8")
            rc, out, err = self._run_cli("--propose-tighten", "--ratchets", str(ratchets), "--history-json", str(history))
            self.assertEqual(rc, 0, msg=err)
            self.assertIn("PROPOSE ci_shellcheck_p95_seconds: current=100 proposed=83 max_14d=75 window=2026-12-01..2026-12-14", out)
            self.assertIn("PROPOSE ci_fractional_seconds: current=2 proposed=1.65 max_14d=1.5 window=2026-12-01..2026-12-14", out)
            self.assertNotIn("ci_slowest_test_file_seconds", out)
            self.assertEqual(ratchets.read_text(encoding="utf-8"), before_text)

            # With --write, update atomically and monotonically.
            rc, out, err = self._run_cli(
                "--propose-tighten",
                "--write",
                "--ratchets", str(ratchets),
                "--history-json", str(history),
            )
            self.assertEqual(rc, 0, msg=err)
            self.assertIn("updated 2 ceiling(s)", out)
            updated = json.loads(ratchets.read_text(encoding="utf-8"))
            self.assertEqual(updated["ratchets"]["ci_shellcheck_p95_seconds"]["ceiling"], 83)
            self.assertEqual(updated["ratchets"]["ci_slowest_test_file_seconds"]["ceiling"], 200)
            self.assertEqual(updated["ratchets"]["ci_fractional_seconds"]["ceiling"], 1.65)

            # Re-running against same history is now a no-op (monotonic idempotency).
            rc, out, err = self._run_cli(
                "--propose-tighten",
                "--write",
                "--ratchets", str(ratchets),
                "--history-json", str(history),
            )
            self.assertEqual(rc, 0, msg=err)
            self.assertIn("no tighten proposals", out)

    def test_propose_tighten_noop_under_14_days_or_with_gap_or_under_20_percent(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            ratchets = self._write_json(tmp / "ratchets.json", {
                "version": 1,
                "ratchets": {
                    "short_window": {"ceiling": 100, "unit": "seconds", "source": "ci"},
                    "gapped_window": {"ceiling": 100, "unit": "seconds", "source": "ci"},
                    "under_20pct": {"ceiling": 100, "unit": "seconds", "source": "ci"},
                    "exact_20pct": {"ceiling": 100, "unit": "seconds", "source": "ci"},
                },
            })
            gapped = _make_daily_series("2026-12-01", 15, 50)
            del gapped[7]  # breaks continuous 14-day window ending 2026-12-15
            history = self._write_json(tmp / "history.json", {
                "metrics": {
                    "short_window": _make_daily_series("2026-12-01", 13, 50),
                    "gapped_window": gapped,
                    "under_20pct": _make_daily_series("2026-12-01", 14, 81),
                    "exact_20pct": _make_daily_series("2026-12-01", 14, 80),
                },
            })
            rc, out, err = self._run_cli("--propose-tighten", "--ratchets", str(ratchets), "--history-json", str(history))
            self.assertEqual(rc, 0, msg=err)
            self.assertNotIn("short_window", out)
            self.assertNotIn("gapped_window", out)
            self.assertNotIn("under_20pct", out)
            self.assertIn("PROPOSE exact_20pct: current=100 proposed=88 max_14d=80 window=2026-12-01..2026-12-14", out)

    def test_propose_tighten_fail_closed_on_bad_history(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            ratchets = self._write_json(tmp / "ratchets.json", {
                "version": 1,
                "ratchets": {"a": {"ceiling": 100, "unit": "seconds", "source": "ci"}},
            })
            rc, _out, err = self._run_cli(
                "--propose-tighten", "--ratchets", str(ratchets), "--history-json", str(tmp / "missing.json"),
            )
            self.assertEqual(rc, 2)
            self.assertIn("cannot read history JSON", err)

            bad = self._write_json(tmp / "bad.json", {"wrong": {}})
            rc, _out, err = self._run_cli("--propose-tighten", "--ratchets", str(ratchets), "--history-json", str(bad))
            self.assertEqual(rc, 2)
            self.assertIn("expected top-level 'metrics' object", err)

            bad_date = self._write_json(tmp / "bad-date.json", {
                "metrics": {"a": [{"date": "not-a-date", "value": 10}]},
            })
            rc, _out, err = self._run_cli(
                "--propose-tighten", "--ratchets", str(ratchets), "--history-json", str(bad_date),
            )
            self.assertEqual(rc, 2)
            self.assertIn("invalid date", err)

    def test_write_refuses_to_loosen_any_ceiling(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            original = {
                "version": 1,
                "ratchets": {"a": {"ceiling": 50, "unit": "seconds", "source": "ci"}},
            }
            path = self._write_json(tmp / "ratchets.json", original)
            with self.assertRaises(self.mod.RatchetError) as ctx:
                self.mod.write_ratchets_monotonic(
                    path,
                    original,
                    [{"name": "a", "current": Decimal("50"), "proposed": 60, "max_14d": Decimal("40")}],
                )
            self.assertIn("refusing to loosen a", str(ctx.exception))
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")), original)


if __name__ == "__main__":
    unittest.main()
