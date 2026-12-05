"""#2365: task-fit routing. --bounded puts Grok first for a builder, --no-ui puts Copilot first for a verifier."""
import contextlib
import importlib.util
import io
import json
import os
import shutil
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("usage_gate_2365", os.path.join(HERE, "..", "usage-gate.py"))
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)
PRESETS = os.path.join(HERE, "..", "..", ".orca", "presets.json")


class TaskFit(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.fleet = os.path.join(self.dir, "fleet-pull.json")
        with open(self.fleet, "w") as handle:
            json.dump({"grok_hosts": ["a"], "copilot_hosts": ["a"]}, handle)

    def pick(self, role, *extra, blocked=(), host="a"):
        def fake_run(provider, *_args, **_kwargs):
            verdict = "blocked" if provider in blocked else "allowed"
            return {"provider": provider, "verdict": verdict, "ceiling": 95, "weekly_used": 10, "reserve": 0}

        env = {"USAGE_GATE_PRESETS": PRESETS, "FLEET_PULL_CONFIG": self.fleet,
               "USAGE_GATE_COPILOT_BLOCK": os.path.join(self.dir, "copilot.json")}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "COPILOT_BLOCK", env["USAGE_GATE_COPILOT_BLOCK"]), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            ug.main(["pick", "--role", role, "--host", host, *extra])
        words = out.getvalue().split()
        return (words[1], words[3]) if words else None

    def test_builder_orders_by_task_fit(self):
        self.assertEqual(self.pick("fullstack-dev")[0], "antigravity")
        self.assertEqual(self.pick("fullstack-dev", "--bounded"), ("grok", "grok-4.7"))
        self.assertEqual(self.pick("fullstack-dev-small"), ("grok", "grok-4.7"))
        self.assertEqual(self.pick("fullstack-dev", "--sensitive")[0], "claude")
        self.assertEqual(self.pick("fullstack-dev", "--sensitive", "--bounded")[0], "claude")
        self.assertEqual(self.pick("fullstack-dev-small", "--sensitive")[0], "claude")

    def test_bounded_falls_back_when_grok_is_full_or_the_host_has_no_grok(self):
        self.assertEqual(self.pick("fullstack-dev", "--bounded", blocked=("grok",))[0], "antigravity")
        self.assertEqual(self.pick("fullstack-dev", "--bounded", host="b")[0], "antigravity")
        self.assertEqual(self.pick("fullstack-dev", "--bounded", blocked=("grok", "antigravity"))[0], "claude")

    def test_broad_and_sensitive_take_grok_after_their_first_choices(self):
        self.assertEqual(self.pick("fullstack-dev", blocked=("antigravity",))[0], "grok")
        self.assertEqual(self.pick("fullstack-dev", "--sensitive", blocked=("claude", "antigravity"))[0], "grok")

    def test_strong_tier_never_takes_grok(self):
        self.assertIsNone(self.pick("fullstack-dev", "--tier", "strong", "--bounded", blocked=("claude", "antigravity")))

    def test_no_ui_picks_copilot_first_for_each_author_family(self):
        for role in ("qa-sdet", "reviewer"):
            for author in ("claude", "gemini", "grok"):
                with self.subTest(role=role, author=author):
                    self.assertEqual(self.pick(role, "--no-ui", "--avoid-family", author), ("copilot", "gpt-6-luna"))

    def test_ui_order_by_author_family(self):
        for role in ("qa-sdet", "reviewer"):
            for author, want in (("claude", "antigravity"), ("grok", "antigravity"), ("gemini", "claude")):
                with self.subTest(role=role, author=author):
                    self.assertEqual(self.pick(role, "--avoid-family", author)[0], want)

    def test_no_ui_falls_back_off_a_non_copilot_host(self):
        self.assertEqual(self.pick("qa-sdet", "--no-ui", "--avoid-family", "claude", host="b")[0], "antigravity")

    def test_strong_roles_never_take_grok_or_copilot(self):
        for role in ug.STRONG_NO_GROK:
            got = self.pick(role, "--no-ui", "--bounded", blocked=("claude", "antigravity"))
            self.assertIsNone(got, role)


if __name__ == "__main__":
    unittest.main()
