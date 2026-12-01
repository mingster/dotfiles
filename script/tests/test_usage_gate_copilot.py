"""Copilot reviewer and verifier in usage-gate.py (#2237)."""
import importlib.util, io, json, os, sys, tempfile, time, unittest, contextlib
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "lib"))
import asdf_pin  # noqa: E402

asdf_pin.pin()
os.environ.setdefault("USAGE_GATE_ORCA", "false")
spec = importlib.util.spec_from_file_location("ug", os.path.join(HERE, "..", "usage-gate.py"))
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)
PRESETS = os.path.join(HERE, "..", "..", ".orca", "presets.json")
ug.antigravity_models = lambda: None
ug.live_workers = lambda provider: []


def run_with(blocked, copilot="allowed", config=None):
    """pick() with every provider in `blocked` blocked and copilot's own verdict set."""
    def fake_run(provider, *a, **k):
        if provider == "copilot":
            return {"provider": provider, "verdict": copilot}
        verdict = "blocked" if provider in blocked else "allowed"
        return {"provider": provider, "verdict": verdict, "ceiling": 95, "weekly_used": 10}
    return fake_run


class CopilotPick(unittest.TestCase):
    def pick(self, role, avoid, blocked, copilot="allowed", models=("gpt-6-luna", "gpt-5.6-luna")):
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": PRESETS}), \
                mock.patch.object(ug, "run", side_effect=run_with(blocked, copilot)), \
                mock.patch.object(ug, "copilot_models", return_value=list(models)):
            return ug.pick(role, avoid, None, 95, 1)

    def test_reviewer_avoid_claude_picks_copilot_when_grok_and_antigravity_are_blocked(self):
        result = self.pick("reviewer", "claude", {"claude", "antigravity", "grok"})
        chosen = result["selected"]
        self.assertEqual((chosen["provider"], chosen["model"]), ("copilot", "gpt-6-luna"))
        self.assertNotEqual(ug.family(chosen), "claude")

    def test_qa_sdet_avoid_claude_picks_copilot_too(self):
        result = self.pick("qa-sdet", "claude", {"claude", "antigravity", "grok"})
        self.assertEqual(result["selected"]["provider"], "copilot")

    def test_antigravity_still_comes_before_copilot(self):
        result = self.pick("reviewer", "claude", {"claude", "grok"})
        self.assertEqual(result["selected"]["provider"], "antigravity")

    def test_a_blocked_copilot_is_not_picked(self):
        result = self.pick("reviewer", "claude", {"claude", "antigravity", "grok"}, copilot="blocked")
        self.assertIsNone(result["selected"])

    def test_a_blocked_first_model_falls_back_to_the_second(self):
        def fake_run(provider, *a, **k):
            if provider == "copilot":
                return {"provider": provider, "verdict": "blocked" if k.get("model") == "gpt-6-luna" else "allowed"}
            return {"provider": provider, "verdict": "blocked", "ceiling": 95, "weekly_used": 10}
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": PRESETS}), \
                mock.patch.object(ug, "run", side_effect=fake_run):
            result = ug.pick("reviewer", "claude", None, 95, 1)
        self.assertEqual(result["selected"]["model"], "gpt-5.6-luna")

    def test_a_claude_model_is_never_a_cross_family_reviewer(self):
        result = self.pick("reviewer", "claude", {"claude", "antigravity", "grok"}, models=("claude-haiku-4.5",))
        self.assertIsNone(result["selected"])

    def test_a_gpt_builder_never_gets_a_gpt_copilot_reviewer(self):
        result = self.pick("reviewer", "gpt", {"claude", "antigravity", "grok"})
        self.assertIsNone(result["selected"])

    def test_copilot_is_never_a_builder(self):
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": PRESETS}), \
                mock.patch.object(ug, "run", side_effect=run_with({"claude", "antigravity", "grok"})):
            result = ug.pick("fullstack-dev", None, None, 95, 1)
        self.assertNotIn("copilot", [c["provider"] for c in result["candidates"]])


class CopilotFamily(unittest.TestCase):
    def test_family_comes_from_the_model_id(self):
        cases = {"gpt-6-luna": "gpt", "mai-code-2-flash": "mai", "kimi-k3": "kimi", "gemini-3.8-flash": "gemini",
                 "grok-4.7": "grok", "claude-haiku-4.5": "claude"}
        for model, family in cases.items():
            self.assertEqual(ug.model_family("copilot", model), family, model)


class CopilotExhaustion(unittest.TestCase):
    def test_out_of_credit_reply_blocks_for_a_cooldown(self):
        with tempfile.TemporaryDirectory() as t:
            path = t + "/copilot-blocked.json"
            self.assertFalse(ug.record_copilot_exhausted("some other error", "gpt-6-luna", now=1000.0, path=path))
            self.assertFalse(os.path.exists(path))
            self.assertTrue(ug.record_copilot_exhausted("Error: You are out of AI credits", None, now=1000.0, path=path))
            with open(path) as f:
                self.assertEqual(json.load(f)["until"], 1000.0 + ug.EXHAUSTED_COOLDOWN)

    def test_a_model_not_offered_to_the_login_blocks_only_that_model(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "COPILOT_BLOCK", t + "/b.json"), \
                mock.patch.object(ug.shutil, "which", return_value="/x/copilot"):
            self.assertTrue(ug.record_copilot_exhausted('Execution failed: Model "gpt-6-luna" is not available.', "gpt-6-luna"))
            self.assertEqual(ug.copilot_result("gpt-6-luna")["verdict"], "blocked")
            self.assertEqual(ug.copilot_result("gpt-5.6-luna")["verdict"], "allowed")

    def test_a_recorded_block_makes_the_gate_blocked_until_it_passes(self):
        with tempfile.TemporaryDirectory() as t:
            path = t + "/copilot-blocked.json"
            with open(path, "w") as f:
                json.dump({"until": time.time() + 600}, f)
            with mock.patch.object(ug, "COPILOT_BLOCK", path), mock.patch.object(ug.shutil, "which", return_value="/x/copilot"):
                self.assertEqual(ug.copilot_result()["verdict"], "blocked")
                with open(path, "w") as f:
                    json.dump({"until": time.time() - 1}, f)
                self.assertEqual(ug.copilot_result()["verdict"], "allowed")

    def test_a_host_without_the_cli_is_blocked(self):
        with mock.patch.object(ug.shutil, "which", return_value=None):
            self.assertEqual(ug.copilot_result()["verdict"], "blocked")

    def test_exhausted_command_records_and_exits_zero(self):
        with tempfile.TemporaryDirectory() as t, \
                mock.patch.object(ug, "COPILOT_BLOCK", t + "/b.json"), \
                mock.patch.object(sys, "stdin", io.StringIO("Execution failed: no AI credits remaining")), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ug.main(["exhausted", "--provider", "copilot", "--model", "gpt-6-luna"]), 0)
            self.assertTrue(os.path.exists(t + "/b.json"))

    def test_a_block_that_cannot_be_written_exits_two_not_one(self):
        with mock.patch.object(ug, "record_copilot_exhausted", side_effect=OSError("disk full")), \
                mock.patch.object(sys, "stdin", io.StringIO("out of AI credits")), \
                contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ug.main(["exhausted", "--provider", "copilot", "--model", "gpt-6-luna"]), 2)

    def test_the_committed_config_names_a_non_claude_model(self):
        with open(os.path.join(HERE, "..", "usage-gate.config.json")) as f:
            models = json.load(f)["copilot"]["models"]
        self.assertEqual(models[:2], ["gpt-6-luna", "gpt-5.6-luna"])
        self.assertTrue(all(ug.model_family("copilot", m) == "gpt" for m in models))



class CopilotBlockFileFailsClosed(unittest.TestCase):
    """A block file that exists but cannot be read or parsed blocks Copilot; a missing one is no block (#2237)."""

    def gate(self, path):
        with mock.patch.object(ug, "COPILOT_BLOCK", path), mock.patch.object(ug.shutil, "which", return_value="/x/copilot"):
            return ug.copilot_result("gpt-6-luna")

    def test_a_missing_block_file_allows_copilot(self):
        with tempfile.TemporaryDirectory() as t:
            self.assertEqual(self.gate(t + "/none.json")["verdict"], "allowed")

    @unittest.skipIf(os.geteuid() == 0, "root reads a mode 000 file")
    def test_an_unreadable_block_file_blocks_copilot(self):
        with tempfile.TemporaryDirectory() as t:
            path = t + "/b.json"
            with open(path, "w") as f:
                json.dump({"until": time.time() + 600}, f)
            os.chmod(path, 0)
            try:
                result = self.gate(path)
            finally:
                os.chmod(path, 0o600)
            self.assertEqual(result["verdict"], "blocked")
            self.assertIn(path, result["reason"])

    def test_a_malformed_block_file_blocks_copilot(self):
        for body in ('{"until": 17', '[1, 2]', '{"until": "soon"}', '{"models": ["gpt-6-luna"]}',
                     '{"models": {"gpt-6-luna": "later"}}', '{"until": ""}', '{"until": []}', '{"until": false}',
                     '{"until": NaN}', '{"until": Infinity}', '{"models": []}', '{"models": {"gpt-6-luna": null}}', 'null'):
            with self.subTest(body=body), tempfile.TemporaryDirectory() as t:
                path = t + "/b.json"
                with open(path, "w") as f:
                    f.write(body)
                self.assertEqual(self.gate(path)["verdict"], "blocked")

    def test_a_well_formed_file_with_absent_keys_is_no_block(self):
        for body in ('{}', '{"models": {}}', '{"until": 0}'):
            with self.subTest(body=body), tempfile.TemporaryDirectory() as t:
                path = t + "/b.json"
                with open(path, "w") as f:
                    f.write(body)
                self.assertEqual(self.gate(path)["verdict"], "allowed")

    def test_recording_over_a_malformed_file_keeps_copilot_blocked(self):
        with tempfile.TemporaryDirectory() as t:
            path = t + "/b.json"
            with open(path, "w") as f:
                f.write('{"models": ["x"]')
            self.assertTrue(ug.record_copilot_exhausted('Model "gpt-5.6-luna" is not available', "gpt-5.6-luna",
                                                        now=time.time(), path=path))
            self.assertEqual(self.gate(path)["verdict"], "blocked")

    def test_recording_over_a_malformed_file_with_no_new_block_leaves_it_blocked(self):
        with tempfile.TemporaryDirectory() as t:
            path = t + "/b.json"
            with open(path, "w") as f:
                f.write("not json")
            self.assertFalse(ug.record_copilot_exhausted("some other error", "gpt-6-luna", path=path))
            self.assertEqual(self.gate(path)["verdict"], "blocked")

    def test_exhausted_command_exits_two_when_the_block_file_breaks_the_record(self):
        with mock.patch.object(ug, "record_copilot_exhausted", side_effect=TypeError("bad shape")), \
                mock.patch.object(sys, "stdin", io.StringIO("out of AI credits")), \
                contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ug.main(["exhausted", "--provider", "copilot", "--model", "gpt-6-luna"]), 2)


if __name__ == "__main__":
    unittest.main()
