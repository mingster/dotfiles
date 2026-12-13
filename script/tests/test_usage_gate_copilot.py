"""Copilot is a reviewer and verifier only, on copilot_hosts, and every unknown fails closed (#2237).

Each case runs the real gate CLI on temp block and fleet config files, so a live block on this host never leaks in.
"""
import importlib.util, json, os, shutil, subprocess, sys, tempfile, time, unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import asdf_pin  # noqa: E402

asdf_pin.pin()
GATE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "usage-gate.py")
CONFIG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "usage-gate.config.json")
HOSTS = ["niteking", "blueDevil"]


class Gate(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.fleet = os.path.join(self.dir, "fleet-pull.json")
        self.block = os.path.join(self.dir, "copilot-blocked.json")
        self.config = os.path.join(self.dir, "usage-gate.config.json")
        with open(CONFIG) as handle:
            config = {k: v for k, v in json.load(handle).items() if k != "pauses"}
        self.write(self.config, config)
        self.write(self.fleet, {"grok_hosts": [], "copilot_hosts": HOSTS})
        self.env = {**os.environ, "FLEET_PULL_CONFIG": self.fleet, "USAGE_GATE_COPILOT_BLOCK": self.block,
                    "USAGE_GATE_CONFIG": self.config, "USAGE_GATE_GROK_FILE": os.path.join(self.dir, "grok.json"),
                    "USAGE_GATE_STATE": self.dir, "USAGE_GATE_ORCA": "false", "AGENT_STATE_DIR": self.dir}

    def write(self, path, data):
        with open(path, "w") as handle:
            handle.write(data if isinstance(data, str) else json.dumps(data))

    def gate(self, *args, stdin=None):
        return subprocess.run([sys.executable, GATE, *args], env=self.env, input=stdin,
                              capture_output=True, text=True, timeout=60)

    def check(self, *args):
        done = self.gate("check", "--provider", "copilot", *args)
        return done.returncode, json.loads(done.stdout or "{}").get("reason")

    def assert_blocked(self, args, cause):
        rc, reason = self.check(*args)
        self.assertEqual(rc, 3, reason)
        self.assertIn(cause, reason or "")


class Check(Gate):
    def test_reviewer_on_a_listed_host_is_allowed(self):
        self.assertEqual(self.check("--role", "reviewer", "--host", "bluedevil", "--model", "gpt-6-luna"), (0, None))

    def test_qa_sdet_from_the_title_is_allowed_and_host_case_does_not_matter(self):
        self.assertEqual(self.check("--title", "#7|qa-sdet", "--host", "BLUEDEVIL"), (0, None))

    def test_missing_role_is_blocked(self):
        self.assert_blocked(["--host", "bluedevil"], "needs a role")

    def test_builder_role_is_blocked(self):
        self.assert_blocked(["--role", "fullstack-dev", "--host", "bluedevil"], "not fullstack-dev")

    def test_builder_title_is_blocked(self):
        self.assert_blocked(["--title", "#7|fullstack-dev", "--host", "bluedevil"], "not fullstack-dev")

    def test_architect_pm_is_blocked(self):
        self.assert_blocked(["--role", "architect-pm", "--host", "bluedevil"], "not architect-pm")

    def test_host_not_listed_is_blocked(self):
        self.assert_blocked(["--role", "reviewer", "--host", "elsewhere"], "host elsewhere not in copilot_hosts")

    def test_miniu_is_blocked(self):
        self.assert_blocked(["--role", "reviewer", "--host", "miniu"], "host miniu not in copilot_hosts")

    def test_key_absent_is_blocked(self):
        self.write(self.fleet, {"grok_hosts": HOSTS})
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "copilot_hosts missing")

    def test_fleet_config_unreadable_is_blocked(self):
        self.write(self.fleet, "{not json")
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "fleet config unreadable")

    def test_missing_block_file_is_allowed(self):
        self.assertFalse(os.path.exists(self.block))
        self.assertEqual(self.check("--role", "reviewer", "--host", "bluedevil")[0], 0)

    def test_live_block_is_blocked_and_an_expired_one_is_not(self):
        self.write(self.block, {"until": time.time() + 600, "models": {}})
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "copilot blocked until")
        self.write(self.block, {"until": time.time() - 600, "models": {}})
        self.assertEqual(self.check("--role", "reviewer", "--host", "bluedevil")[0], 0)

    def test_block_file_unreadable_is_blocked(self):
        os.mkdir(self.block)  # exists but cannot be read as a file
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "block file unreadable")

    def test_block_file_bad_json_is_blocked(self):
        self.write(self.block, "{")
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "block file unreadable")

    def test_block_file_wrong_shape_is_blocked(self):
        self.write(self.block, [1, 2])
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "block file unreadable")

    def test_block_time_not_a_number_is_blocked(self):
        self.write(self.block, {"until": "soon", "models": {}})
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "not a finite number")

    def test_block_time_not_finite_is_blocked(self):
        self.write(self.block, '{"until": Infinity, "models": {}}')
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "not a finite number")

    def test_block_file_missing_a_key_is_blocked(self):
        for partial in ({}, {"until": 0}, {"models": {}}):
            self.write(self.block, partial)
            self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "block file unreadable")

    def test_block_time_out_of_range_is_blocked_with_a_reason(self):
        for block in ('{"until": 1e308, "models": {}}', '{"until": 0, "models": {"gpt-6-luna": 1e308}}'):
            self.write(self.block, block)
            self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "block time is out of range")

    def test_unexpected_exception_is_blocked(self):
        self.write(self.config, {"copilot": "not a mapping"})
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "copilot gate error")


class Exhausted(Gate):
    def exhausted(self, text, *args):
        return self.gate("exhausted", "--provider", "copilot", *args, stdin=text)

    def test_out_of_credit_records_a_block(self):
        done = self.exhausted("Error: you are out of credits")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil"], "copilot blocked until")

    def test_other_reply_is_a_distinct_code(self):
        done = self.exhausted("Review: FAIL, a real finding")
        self.assertEqual(done.returncode, 5, done.stderr)
        self.assertFalse(os.path.exists(self.block))

    def test_a_failed_record_is_neither_recorded_nor_not_exhausted(self):
        self.env["USAGE_GATE_COPILOT_BLOCK"] = os.path.join(self.fleet, "blocked.json")  # parent is a file
        done = self.exhausted("Error: you are out of credits")
        self.assertNotIn(done.returncode, (0, 1, 5))
        self.assertIn("cannot record the copilot block", done.stderr)

    def test_unavailable_model_blocks_that_model_only(self):
        self.assertEqual(self.exhausted('Model "gpt-6-luna" is not available', "--model", "gpt-6-luna").returncode, 0)
        self.assert_blocked(["--role", "reviewer", "--host", "bluedevil", "--model", "gpt-6-luna"], "blocked until")
        self.assertEqual(self.check("--role", "reviewer", "--host", "bluedevil", "--model", "gpt-5.6-luna")[0], 0)


class Pick(Gate):
    """In process, so the Antigravity CLI never runs: Grok has a live block file and Antigravity and Claude are paused."""

    def setUp(self):
        super().setUp()
        with open(self.config) as handle:
            config = json.load(handle)
        config["pauses"] = [{"provider": p, "until": "2999-01-01"} for p in ("antigravity", "claude")]
        self.write(self.config, config)
        self.write(self.env["USAGE_GATE_GROK_FILE"], {"until": time.time() + 3600})
        spec = importlib.util.spec_from_file_location("ug_copilot", GATE)
        self.ug = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.ug)
        self.ug.CONFIG, self.ug.COPILOT_BLOCK = self.config, self.block
        self.ug.GROK_BLOCK_FILE = self.env["USAGE_GATE_GROK_FILE"]
        self.ug.antigravity_models = lambda: None
        self.ug.live_workers = lambda provider, *a: []
        self.ug.grok_cli_here = lambda: True  # a CI runner has no grok CLI (#2539)
        presets = os.path.join(os.path.dirname(GATE), "..", ".orca", "presets.json")
        patcher = mock.patch.dict(os.environ, {"FLEET_PULL_CONFIG": self.fleet, "USAGE_GATE_PRESETS": presets,
                                               "USAGE_GATE_PROJECT_PRESETS": ""})
        patcher.start()
        self.addCleanup(patcher.stop)

    def pick(self, role, avoid=None, host="bluedevil"):
        return self.ug.pick(role, avoid, None, None, None, hosts=[host])

    def test_reviewer_falls_to_copilot_on_a_copilot_host(self):
        data = self.pick("reviewer", "claude")
        rows = {(c["provider"], c["model"]): c["verdict"] for c in data["candidates"]}
        self.assertEqual(rows[("grok", "grok-4.7")], "blocked")
        self.assertTrue([v for (p, _), v in rows.items() if p == "antigravity"], rows)
        self.assertTrue(all(v == "blocked" for (p, _), v in rows.items() if p == "antigravity"), rows)
        self.assertEqual((data["selected"]["provider"], data["selected"]["model"]), ("copilot", "gpt-6-luna"))

    def test_qa_sdet_falls_to_copilot_too(self):
        self.assertEqual(self.pick("qa-sdet", "claude")["selected"]["provider"], "copilot")

    def test_miniu_never_gets_copilot(self):
        data = self.pick("reviewer", "claude", host="miniu")
        self.assertNotEqual((data["selected"] or {}).get("provider"), "copilot")

    def test_copilot_never_enters_a_builder_chain(self):
        for role in ("fullstack-dev", "fullstack-dev-strong", "architect-pm"):
            data = self.pick(role)
            self.assertNotIn("copilot", [c["provider"] for c in data["candidates"]], role)


class ClaudeBuiltVerifier(Pick):
    """Owner 2026-12-11 (#2439): Copilot, Grok, Antigravity, then a different Claude model. Never Cursor.
    Antigravity is paused here; AntigravityIsLast has it available."""

    def setUp(self):
        super().setUp()
        with open(self.config) as handle:
            config = json.load(handle)
        config["pauses"] = [{"provider": "antigravity", "until": "2999-01-01"}]
        self.write(self.config, config)
        claude = {"provider": "claude", "verdict": "allowed", "ceiling": 99, "weekly_used": 10, "reserve": 0}
        real_run = self.ug.run
        self.ug.run = lambda provider, *a, **k: claude if provider == "claude" else real_run(provider, *a, **k)

    def picked(self, role):
        data = self.pick(role, "claude")
        selected = data["selected"]
        self.assertNotIn("cursor", [c["provider"] for c in data["candidates"]])
        return selected, data

    def test_antigravity_and_grok_blocked_picks_copilot(self):
        for role in ("qa-sdet", "reviewer"):
            selected, _ = self.picked(role)
            self.assertEqual((selected["provider"], selected["model"]), ("copilot", "gpt-6-luna"), role)

    def test_copilot_blocked_too_picks_a_different_claude_model(self):
        self.write(self.block, {"until": time.time() + 3600, "models": {}})
        for role in ("qa-sdet", "reviewer"):
            selected, _ = self.picked(role)
            self.assertEqual(selected["provider"], "claude", role)
            self.assertTrue(selected["same_family_fallback"], role)

    def test_same_family_fallback_skips_the_builders_model(self):
        self.write(self.block, {"until": time.time() + 3600, "models": {}})
        data = self.ug.pick("qa-sdet", "claude", None, None, None, hosts=["bluedevil"], avoid_model="opus")
        self.assertEqual(data["selected"]["model"], "fable")

    def test_a_free_grok_beats_copilot(self):
        # #2539 (owner 2026-12-13): Grok before Copilot for a Claude-built PR
        os.remove(self.env["USAGE_GATE_GROK_FILE"])
        self.write(self.fleet, {"grok_hosts": [HOSTS[1].lower()], "copilot_hosts": HOSTS})
        selected, _ = self.picked("qa-sdet")
        self.assertEqual(selected["provider"], "grok")


class AntigravityIsLast(ClaudeBuiltVerifier):
    """#2439: Antigravity has room and still verifies a Claude build only when Grok and Copilot cannot (#2539)."""

    def setUp(self):
        super().setUp()
        with open(self.config) as handle:
            config = json.load(handle)
        config["pauses"] = []
        self.write(self.config, config)
        antigravity = {"provider": "antigravity", "verdict": "allowed", "ceiling": 95, "weekly_used": 1, "reserve": 0}
        paused_run = self.ug.run
        self.ug.run = lambda provider, *a, **k: (antigravity if provider == "antigravity"
                                                 else paused_run(provider, *a, **k))

    def free_grok(self):
        os.remove(self.env["USAGE_GATE_GROK_FILE"])
        self.write(self.fleet, {"grok_hosts": [HOSTS[1].lower()], "copilot_hosts": HOSTS})

    def block_copilot(self):
        self.write(self.block, {"until": time.time() + 3600, "models": {}})

    # Inherited cases assume Antigravity is paused.
    test_antigravity_and_grok_blocked_picks_copilot = None
    test_copilot_blocked_too_picks_a_different_claude_model = None
    test_same_family_fallback_skips_the_builders_model = None
    test_a_free_grok_beats_copilot = None
    test_reviewer_falls_to_copilot_on_a_copilot_host = None
    test_qa_sdet_falls_to_copilot_too = None

    def test_grok_first_while_copilot_and_antigravity_have_room(self):
        self.free_grok()
        for role in ("qa-sdet", "reviewer"):
            selected, _ = self.picked(role)
            self.assertEqual((selected["provider"], selected["model"]), ("grok", "grok-4.7"), role)

    def test_copilot_second_when_grok_is_blocked(self):
        for role in ("qa-sdet", "reviewer"):
            selected, _ = self.picked(role)
            self.assertEqual((selected["provider"], selected["model"]), ("copilot", "gpt-6-luna"), role)

    def test_grok_still_first_when_copilot_is_blocked(self):
        self.free_grok()
        self.block_copilot()
        for role in ("qa-sdet", "reviewer"):
            self.assertEqual(self.picked(role)[0]["provider"], "grok", role)

    def test_antigravity_when_copilot_and_grok_are_blocked(self):
        self.block_copilot()
        for role in ("qa-sdet", "reviewer"):
            selected, _ = self.picked(role)
            self.assertEqual((selected["provider"], selected["model"]), ("antigravity", "gemini-4-neon-high"), role)
            self.assertNotIn("same_family_fallback", selected)

    def test_avoid_provider_antigravity_still_picks_copilot(self):
        data = self.ug.pick("qa-sdet", "claude", None, None, None, avoid_provider="antigravity", hosts=[HOSTS[1]])
        self.assertEqual(data["selected"]["provider"], "copilot")

    def test_all_three_blocked_falls_back_to_another_claude_model(self):
        self.block_copilot()
        self.ug.run = (lambda run: lambda provider, *a, **k: {"provider": provider, "verdict": "blocked"}
                       if provider == "antigravity" else run(provider, *a, **k))(self.ug.run)
        for role in ("qa-sdet", "reviewer"):
            selected, _ = self.picked(role)
            self.assertEqual(selected["provider"], "claude", role)
            self.assertTrue(selected["same_family_fallback"], role)


if __name__ == "__main__":
    unittest.main()
