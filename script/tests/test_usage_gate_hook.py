import contextlib, importlib.util, io, json, os, subprocess, sys, tempfile, time, unittest
from unittest import mock
from datetime import datetime, timezone
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import asdf_pin  # noqa: E402
asdf_pin.pin()  # before any test sets HOME
HOOK = os.path.join(os.path.dirname(__file__), "..", "usage-gate-hook.py")
FUT = time.time() + 3 * 86400


class Hook(unittest.TestCase):
    def setUp(self):
        self._saved_load = os.environ.get("FLEET_WATCH_TEST_LOAD_PER_CORE")
        self._saved_free = os.environ.get("FLEET_WATCH_TEST_FREE_GB")
        os.environ["FLEET_WATCH_TEST_LOAD_PER_CORE"] = "0.20"
        os.environ["FLEET_WATCH_TEST_FREE_GB"] = "12"
        self.tmp = tempfile.TemporaryDirectory()
        self.state = self.tmp.name + "/state"
        self.presets = self.tmp.name + "/presets.json"
        with open(self.presets, "w") as f:
            json.dump({"roles": {"fullstack-dev": {"tier": "workhorse", "chain": [
                {"provider": "claude", "model": "sonnet"},
                {"provider": "cursor", "model": "composer-test"}]}}}, f)
        os.makedirs(self.tmp.name + "/bin")
        for command in ("security",):
            path = self.tmp.name + "/bin/" + command
            with open(path, "w") as f:
                f.write("#!/bin/sh\nexit 1\n")
            os.chmod(path, 0o755)
        os.makedirs(self.state)

    def tearDown(self):
        if self._saved_load is None:
            os.environ.pop("FLEET_WATCH_TEST_LOAD_PER_CORE", None)
        else:
            os.environ["FLEET_WATCH_TEST_LOAD_PER_CORE"] = self._saved_load
        if self._saved_free is None:
            os.environ.pop("FLEET_WATCH_TEST_FREE_GB", None)
        else:
            os.environ["FLEET_WATCH_TEST_FREE_GB"] = self._saved_free
        self.tmp.cleanup()

    def claude(self, pct, baseline=None, written_at=None):
        json.dump({"seven_day": {"used_percentage": pct, "resets_at": FUT}, "_written_at": written_at or time.time()},
                  open(self.state + "/claude-rate-limits.json", "w"))
        if baseline is not None:
            today = datetime.now().strftime("%Y-%m-%d")
            json.dump({"date": today, "baseline": baseline, "resets_at": FUT}, open(self.state + "/claude.json", "w"))

    def idle_orca(self):
        """An orca stub that lists one run with no workers, so the live grok count reads 0."""
        path = self.tmp.name + "/bin/orca-idle"
        with open(path, "w") as f:
            f.write("#!/bin/sh\nif [ \"$2\" = run-list ]; then echo '{\"ok\":true,\"result\":{\"runs\":[{\"id\":\"r1\"}]}}'; "
                    "else echo '{\"ok\":true,\"result\":{\"workers\":[]}}'; fi\n")
        os.chmod(path, 0o755)
        return path

    def clear_allow_cache(self):
        for name in os.listdir(self.state):
            if name.startswith("hook-allow-"):
                os.remove(os.path.join(self.state, name))

    def run_hook(self, command, tool="Bash", presets=True, orca="false", keep_cache=False):
        if not keep_cache:
            self.clear_allow_cache()  # each call reads the gate, unless a test is about the cache
        env = dict(os.environ, HOME=self.tmp.name, PATH=self.tmp.name + "/bin:" + os.environ["PATH"], USAGE_GATE_STATE=self.state, USAGE_GATE_ORCA=orca, USAGE_GATE_PRESETS=self.presets)
        env["FLEET_WATCH_TEST_LOAD_PER_CORE"] = "0.20"
        env["FLEET_WATCH_TEST_FREE_GB"] = "12"
        config = json.load(open(os.path.join(os.path.dirname(HOOK), "usage-gate.config.json")))
        config.pop("pauses", None)  # the committed grok pause is date bound; these cases test the hook
        env["USAGE_GATE_CONFIG"] = self.tmp.name + "/usage-gate.config.json"
        json.dump(config, open(env["USAGE_GATE_CONFIG"], "w"))
        if not presets:
            del env["USAGE_GATE_PRESETS"]
        r = subprocess.run([sys.executable, HOOK], input=json.dumps({"tool_name": tool, "tool_input": {"command": command}}),
                           capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 0)
        deny = json.loads(r.stdout)["hookSpecificOutput"]["permissionDecisionReason"] if r.stdout.strip() else None
        return deny, r.stderr

    def test_allowed_under_cap(self):
        self.claude(11)
        deny, err = self.run_hook("orca orchestration worker-start --task t --agent claude --json")
        self.assertIsNone(deny)
        self.assertIn("no known role prefix", err)

    def test_blocked_at_weekly_ceiling(self):
        self.claude(100)
        deny, _ = self.run_hook("orca orchestration worker-start --task t --worktree current --agent claude")
        self.assertIn("blocked claude: weekly ceiling", deny)
        self.assertIn("Resets " + time.strftime("%a %d %b %H:%M %Z", time.localtime(FUT)) + " (local time)", deny)

    def test_allow_is_cached_and_a_block_is_never_cached(self):
        cmd = "orca orchestration worker-start --task t --agent claude --json"
        self.claude(11)
        self.assertIsNone(self.run_hook(cmd, keep_cache=True)[0])
        self.assertTrue(os.path.isfile(self.state + "/hook-allow-claude-.json"))
        self.claude(100)  # the gate would block now, but the allow is 30 s fresh
        self.assertIsNone(self.run_hook(cmd, keep_cache=True)[0])
        entry = json.load(open(self.state + "/hook-allow-claude-.json"))
        entry["at"] -= 60  # expired: the next call reads the gate again
        json.dump(entry, open(self.state + "/hook-allow-claude-.json", "w"))
        self.assertIn("blocked claude: weekly ceiling", self.run_hook(cmd, keep_cache=True)[0] or "")
        os.remove(self.state + "/hook-allow-claude-.json")
        self.assertIn("blocked claude: weekly ceiling", self.run_hook(cmd, keep_cache=True)[0] or "")
        self.assertFalse(os.path.exists(self.state + "/hook-allow-claude-.json"))

    def test_daily_cap_does_not_deny_a_start(self):
        self.claude(65, baseline=40)  # 25 spent; cap = 55 left over about 3.5 days
        deny, _ = self.run_hook('orca orchestration worker-start --spec "fix x; then y" --agent=claude')
        self.assertIsNone(deny)

    def test_agent_from_a_shell_variable_or_loop_is_gated(self):
        self.claude(100)
        for cmd in ('A=claude; orca orchestration worker-start --task t --agent "$A"',
                    "for a in claude cursor; do orca orchestration worker-start --task t --agent ${a}; done",
                    "(orca orchestration worker-start --task t --agent claude)"):
            self.assertIn("blocked claude", self.run_hook(cmd)[0] or "", cmd)

    def test_heredoc_text_is_not_a_command(self):
        self.claude(100)
        cmd = "git commit -F - <<'EOF'\nDocs: don't run orca orchestration worker-start --agent claude\nEOF"
        self.assertEqual(self.run_hook(cmd), (None, ""))

    def test_empty_or_heredoc_spec_is_denied_before_orca(self):
        # 2026-10-28: a heredoc inside $( ) expanded to an empty --spec and Orca got no brief.
        self.claude(11)
        for cmd in ('orca orchestration worker-start --task t --agent claude --spec ""',
                    "orca orchestration worker-start --task t --agent claude --spec \"$(cat <<'EOF'\nDo x.\nEOF\n)\""):
            self.assertIn("empty --spec", self.run_hook(cmd)[0] or "", cmd)
        deny, _ = self.run_hook('orca orchestration worker-start --task t --agent claude --spec "$(cat brief.md)"')
        self.assertIsNone(deny)

    def test_one_blocked_start_in_a_chain_blocks_the_command(self):
        self.composer_pool(40, 38); self.claude(100)
        deny, _ = self.run_hook("orca orchestration worker-start --task a --agent cursor && "
                                "orca orchestration worker-start --task b \\\n  --agent claude")
        self.assertIn("claude", deny); self.assertNotIn("cursor", deny)

    def test_unknown_provider_is_denied(self):
        deny, _ = self.run_hook("orca orchestration worker-start --task t --agent unknown")
        self.assertIn("no usage reading for agent unknown", deny or "")

    def test_start_without_agent_is_denied(self):
        deny, _ = self.run_hook("orca orchestration worker-start --task t")
        self.assertIn("no usage reading", deny or "")

    def run_stubbed_pool_hook(self, command, provider="antigravity", unavailable_model=None, busy=False):
        spec = importlib.util.spec_from_file_location("hook", HOOK)
        hook = importlib.util.module_from_spec(spec)
        with mock.patch("sys.stdin", io.StringIO('{"tool_name":"Read"}')), \
                mock.patch("sys.exit"):
            spec.loader.exec_module(hook)

        def gate(argv, **kwargs):
            if argv[2] == "link":
                return mock.Mock(returncode=0)
            self.assertEqual(argv[:5], [sys.executable, hook.GATE, "check", "--provider", provider])
            extra = argv[5:]
            allowed = extra in ([], ["--model", "gemini-flash"]) if provider == "antigravity" else extra == []
            if busy:
                return mock.Mock(returncode=3, stdout=json.dumps({"reason": "one live grok worker per host"}))
            if unavailable_model and extra == ["--model", unavailable_model]:
                return mock.Mock(returncode=4, stdout=json.dumps({"reason": "no pool reading"}))
            if unavailable_model and not extra:
                allowed = False
            if extra == ["--model", "unknown-model"]:
                return mock.Mock(returncode=4, stdout=json.dumps({"reason": "unknown model"}))
            if extra == ["--model", "--x"]:
                return mock.Mock(returncode=2, stdout="")
            if provider == "cursor" and extra == ["--model", "gpt-5.6-sol-high"]:
                return mock.Mock(returncode=4, stdout=json.dumps({
                    "reason": "auto+composer allowance does not measure Cursor model gpt-5.6-sol-high; "
                              "read the Cursor dashboard",
                    "source": "summary"}))
            return mock.Mock(returncode=0 if allowed else 3, stdout=json.dumps({
                "weekly_used": 0 if allowed else 100, "ceiling": 95}))

        data = {"tool_name": "Bash", "tool_input": {"command": command}}
        self.clear_allow_cache()
        with mock.patch("sys.stdin", io.StringIO(json.dumps(data))), \
                mock.patch.dict(os.environ, {"USAGE_GATE_STATE": self.state}), \
                mock.patch.object(hook.subprocess, "run", side_effect=gate) as run, \
                mock.patch.object(hook, "routing", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            hook.main()
        return out.getvalue(), [call.args[0][5:] for call in run.call_args_list if call.args[0][2] != "link"]

    def test_antigravity_gemini_allowed_while_claude_pool_blocked(self):
        for option in ("--model gemini-flash", "--model=gemini-flash", "--model 'gemini-flash'"):
            with self.subTest(option=option):
                out, checks = self.run_stubbed_pool_hook(
                    "orca orchestration worker-start --agent antigravity " + option)
                self.assertEqual(out, "")
                self.assertEqual(checks, [["--model", "gemini-flash"]])

    def test_antigravity_claude_pool_still_denied(self):
        out, checks = self.run_stubbed_pool_hook(
            "orca orchestration worker-start --agent antigravity --model claude-sonnet")
        self.assertIn("blocked antigravity: weekly ceiling", out)
        self.assertEqual(checks, [["--model", "claude-sonnet"]])

    def test_antigravity_without_model_uses_default_flash_pool(self):
        out, checks = self.run_stubbed_pool_hook(
            "orca orchestration worker-start --agent antigravity")
        self.assertEqual(out, "")
        self.assertEqual(checks, [[]])

    def test_antigravity_missing_named_pool_never_uses_exhausted_flash(self):
        for model in ("gemini-4-neon-low", "claude-sonnet", "unknown-model"):
            with self.subTest(model=model):
                out, checks = self.run_stubbed_pool_hook(
                    "orca orchestration worker-start --agent antigravity --model " + model,
                    unavailable_model=model)
                self.assertIn("no usage reading for antigravity", out)
                self.assertEqual(checks, [["--model", model]])

    def test_antigravity_invalid_model_arguments_use_default_flash_pool(self):
        for option in ('--model "$M"', "--model=--x", "--model -h",
                       "--model gemini-flash --model claude-sonnet",
                       "--model claude-sonnet --model=gemini-flash"):
            with self.subTest(option=option):
                out, checks = self.run_stubbed_pool_hook(
                    "orca orchestration worker-start --agent antigravity " + option)
                self.assertEqual(out, "")
                self.assertEqual(checks[-1], [])

    def test_antigravity_chain_checks_each_model_and_model_less_start(self):
        for suffix, expected in (("--model claude-sonnet", ["--model", "claude-sonnet"]),
                                 ("", [])):
            with self.subTest(suffix=suffix):
                out, checks = self.run_stubbed_pool_hook(
                    "orca orchestration worker-start --agent antigravity --model gemini-flash && "
                    "orca orchestration worker-start --agent antigravity " + suffix)
                if suffix:
                    self.assertIn("blocked antigravity: weekly ceiling", out)
                else:
                    self.assertEqual(out, "")
                self.assertEqual(checks, [["--model", "gemini-flash"], expected])

    def test_claude_does_not_forward_model(self):
        out, checks = self.run_stubbed_pool_hook(
            "orca orchestration worker-start --agent claude --model gemini-flash",
            provider="claude")
        self.assertEqual(out, "")
        self.assertEqual(checks, [[]])

    def test_grok_is_gated_like_the_other_agents(self):
        out, checks = self.run_stubbed_pool_hook(
            "orca orchestration worker-start --agent grok --model grok-4.7", provider="grok")
        self.assertEqual(out, "")
        self.assertEqual(checks, [[]])

    def test_grok_denial_names_the_live_worker_rule(self):
        out, checks = self.run_stubbed_pool_hook(
            "orca orchestration worker-start --agent grok --model grok-4.7", provider="grok", busy=True)
        self.assertIn("Usage gate blocked grok: one live grok worker per host", out)
        self.assertNotIn("weekly ceiling", out)

    def test_cursor_forwards_model_to_gate_check(self):
        _, checks = self.run_stubbed_pool_hook(
            "orca orchestration worker-start --agent cursor --model gpt-5.6-sol-high",
            provider="cursor")
        self.assertEqual(checks, [["--model", "gpt-5.6-sol-high"]])

    def cursor(self, pct, baseline):
        ends = datetime.fromtimestamp(FUT, timezone.utc).isoformat()
        json.dump({"billingCycleStart": "2026-09-25T00:00:00+00:00", "billingCycleEnd": ends,
                   "individualUsage": {"plan": {"enabled": True, "totalPercentUsed": pct}}},
                  open(self.state + "/summary.json", "w"))
        json.dump({"date": datetime.now().strftime("%Y-%m-%d"), "baseline": baseline, "resets_at": FUT.__float__()},
                  open(self.state + "/cursor.json", "w"))
        os.environ["USAGE_GATE_CURSOR_SUMMARY"] = self.state + "/summary.json"
        self.addCleanup(os.environ.pop, "USAGE_GATE_CURSOR_SUMMARY", None)

    def composer_pool(self, auto_pct, baseline):
        ends = datetime.fromtimestamp(FUT, timezone.utc).isoformat()
        json.dump({"billingCycleStart": "2026-09-25T00:00:00+00:00", "billingCycleEnd": ends,
                   "individualUsage": {"plan": {"enabled": True, "totalPercentUsed": auto_pct,
                                                "autoPercentUsed": auto_pct, "apiPercentUsed": 100}}},
                  open(self.state + "/summary.json", "w"))
        json.dump({"date": datetime.now().strftime("%Y-%m-%d"), "baseline": baseline, "resets_at": FUT},
                  open(self.state + "/cursor.json", "w"))
        os.environ["USAGE_GATE_CURSOR_SUMMARY"] = self.state + "/summary.json"
        self.addCleanup(os.environ.pop, "USAGE_GATE_CURSOR_SUMMARY", None)

    def test_cursor_non_composer_model_is_denied_when_composer_pool_has_headroom(self):
        cmd = ("orca orchestration worker-start --task t --agent cursor --model gpt-5.6-sol-high "
               "--task-title 'qa-sdet - review'")
        self.composer_pool(16, 14)
        deny, _ = self.run_hook(cmd)
        self.assertIn("no usage reading for cursor", deny or "")

    def test_cursor_non_composer_model_with_unreadable_summary_is_denied(self):
        cmd = "orca orchestration worker-start --task t --agent cursor --model gpt-5.6-sol-high"
        self.cursor(10, 8)
        deny, _ = self.run_hook(cmd)
        self.assertIn("no usage reading for cursor", deny or "")

    def test_cursor_non_composer_model_blocked_at_exhausted_composer_pool(self):
        cmd = "orca orchestration worker-start --task t --agent cursor --model gpt-5.6-sol-high"
        self.composer_pool(100, 90)  # Cursor included ceiling is 100
        deny, err = self.run_hook(cmd)
        self.assertIn("blocked cursor", deny or "")
        self.assertNotIn("no usage reading for cursor", err)

    def test_cursor_aggregate_usage_alone_is_denied(self):
        cmd = "orca orchestration worker-start --task t --agent cursor"
        self.cursor(40, 38)
        self.assertIn("no usage reading for cursor", self.run_hook(cmd)[0] or "")

    def test_no_reading_is_denied(self):
        deny, _ = self.run_hook("orca orchestration worker-start --task t --agent claude")
        self.assertIn("gate exit 4", deny or "")

    def test_stale_reading_at_ceiling_still_blocks_before_reset(self):
        self.claude(99, written_at=time.time() - 7 * 3600)
        deny, _ = self.run_hook("orca orchestration worker-start --task t --agent claude")
        self.assertIn("gate exit 4", deny or "")

    def test_stale_reading_under_ceiling_is_denied(self):
        self.claude(50, written_at=time.time() - 7 * 3600)
        deny, _ = self.run_hook("orca orchestration worker-start --task t --agent claude")
        self.assertIn("gate exit 4", deny or "")

    def test_other_commands_pass_without_running_the_gate(self):
        self.claude(100)
        for cmd in ("git status", "orca orchestration check --terminal x --json", "grep worker-start notes.md"):
            self.assertEqual(self.run_hook(cmd), (None, ""))
        self.assertEqual(self.run_hook("orca orchestration worker-start --agent claude", tool="Read"), (None, ""))
        self.assertFalse(os.path.exists(self.state + "/claude.json"))

    def test_start_must_use_pick_even_on_retry(self):
        self.claude(44, baseline=40)
        # Antigravity has no reading here, so a builder pick is Claude (Grok never builds, owner 2026-12-03).
        orca = self.idle_orca()
        for retry in ("", " --retry-of dispatch_old"):
            deny, err = self.run_hook("orca orchestration worker-start --task t --agent grok "
                                    "--task-title 'fullstack-dev - job'" + retry, orca=orca)
            self.assertIsNone(deny)
            self.assertIn("pick recommends claude", err)
            self.assertIn("claude headroom", err)
        deny, err = self.run_hook("orca orchestration worker-start --agent claude "
                                  "--task-title 'fullstack-dev - job'", orca=orca)
        self.assertIsNone(deny)
        self.assertNotIn("pick recommends", err)

    def test_remote_start_must_use_the_start_tool(self):
        self.claude(10)
        for cmd in ("orca orchestration worker-start --on niteking --agent claude --spec x",
                    "orca orchestration worker-start --on=niteking --agent claude --spec x"):
            self.assertIn("start-remote-worker.sh", self.run_hook(cmd)[0] or "", cmd)

    def test_override_does_not_allow_a_direct_remote_start(self):
        self.claude(10)
        cmd = "USAGE_GATE_OVERRIDE=why orca orchestration worker-start --on niteking --agent claude --spec x"
        self.assertIn("start-remote-worker.sh", self.run_hook(cmd)[0] or "")

    def test_remote_word_in_spec_text_is_not_a_remote_start(self):
        self.claude(10)
        self.assertIsNone(self.run_hook("orca orchestration worker-start --agent claude --spec 'use --on x'")[0])

    def test_stale_preset_is_repaired_before_its_roles_are_read(self):
        self.claude(10)
        dotfiles = self.tmp.name + "/dotfiles/.orca"
        os.makedirs(dotfiles)
        os.makedirs(self.tmp.name + "/.orca")
        os.rename(self.presets, dotfiles + "/presets.json")
        with open(self.tmp.name + "/.orca/presets.json", "w") as f:
            json.dump({"roles": {}}, f)
        err = self.run_hook("orca orchestration worker-start --agent claude "
                            "--task-title 'fullstack-dev - x' --spec x", presets=False)[1]
        self.assertNotIn("no known role prefix", err)
        self.assertTrue(os.path.islink(self.tmp.name + "/.orca/presets.json"))

    def test_unknown_role_warns(self):
        self.composer_pool(90, 85)
        self.claude(41, baseline=40)
        deny, err = self.run_hook("orca orchestration worker-start --agent cursor --task-title 'mystery - job'")
        self.assertIsNone(deny)
        self.assertIn("no known role prefix", err)

    def test_override_allows_routing_mismatch_logs_reason_and_keeps_daily_cap(self):
        self.composer_pool(90, 85)
        self.claude(44, baseline=40)
        cmd = "USAGE_GATE_OVERRIDE='provider outage' orca orchestration worker-start --agent cursor " \
              "--task-title 'fullstack-dev - job'"
        self.assertIsNone(self.run_hook(cmd)[0])
        with open(self.state + "/overrides.log") as f:
            log = f.read()
        self.assertIn("provider outage", log)
        self.assertIn("fullstack-dev", log)
        cmd = cmd.replace("--agent cursor", "--agent claude")
        self.claude(80, baseline=40)
        self.assertIsNone(self.run_hook(cmd)[0])
        self.claude(99)
        self.assertIn("weekly ceiling", self.run_hook(cmd)[0] or "")

    def test_override_only_applies_to_its_command_and_not_spec_text(self):
        self.claude(44, baseline=40)
        orca = self.idle_orca()
        start = "orca orchestration worker-start --agent grok --task-title 'fullstack-dev - job'"
        for cmd in ("USAGE_GATE_OVERRIDE=outage " + start + " && " + start,
                    start + " --spec 'USAGE_GATE_OVERRIDE=outage'",
                    "echo USAGE_GATE_OVERRIDE=outage; " + start):
            self.assertIsNone(self.run_hook(cmd, orca=orca)[0])
            self.assertIn("pick recommends claude", self.run_hook(cmd, orca=orca)[1])

    def test_unknown_role_override_is_also_logged(self):
        self.claude(44)
        deny, err = self.run_hook("USAGE_GATE_OVERRIDE='manual recovery' orca orchestration worker-start "
                                  "--agent claude --task-title 'unknown - job'")
        self.assertIsNone(deny)
        self.assertIn("no known role prefix", err)
        with open(self.state + "/overrides.log") as f:
            self.assertIn("manual recovery", f.read())


class WorkerCeilingCache2515(unittest.TestCase):
    """#2515: a 30 s cached allow never lets a worker start past the Antigravity worker ceiling."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        spec = importlib.util.spec_from_file_location("hook2515", HOOK)
        self.hook = importlib.util.module_from_spec(spec)
        with mock.patch("sys.stdin", io.StringIO('{"tool_name":"Read"}')), mock.patch("sys.exit"):
            spec.loader.exec_module(self.hook)

    def start(self, title, verdict):
        """Run the hook on one Antigravity worker start; the gate check answers with verdict."""
        checks = []

        def gate(argv, **kwargs):
            if argv[2] == "link":
                return mock.Mock(returncode=0)
            checks.append(argv[3:])
            return mock.Mock(returncode=0 if verdict == "allowed" else 3, stdout=json.dumps(
                {"verdict": verdict, "weekly_used": 92, "ceiling": 90, "blocked_until_local": "soon"}))

        command = ("orca orchestration worker-start --agent antigravity --model gemini-4-neon-high "
                   f"--task-title '{title}' --spec brief")
        data = {"tool_name": "Bash", "tool_input": {"command": command}}
        with mock.patch("sys.stdin", io.StringIO(json.dumps(data))), \
                mock.patch.dict(os.environ, {"USAGE_GATE_STATE": self.tmp.name}), \
                mock.patch.object(self.hook.subprocess, "run", side_effect=gate), \
                mock.patch.object(self.hook, "routing", return_value=None), \
                mock.patch.object(self.hook, "coordinator_overflow", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            self.hook.main()
        return out.getvalue(), checks

    def test_worker_start_after_a_fresh_allow_still_runs_the_gate(self):
        # An elon allow at 94%, or a worker allow at 89% before a new worker added reserve, is fresh for 30 s.
        out, checks = self.start("#7|elon", "allowed")
        self.assertEqual(out, "")
        self.assertEqual(checks, [["--provider", "antigravity", "--model", "gemini-4-neon-high", "--role", "elon"]])
        out, checks = self.start("#8|fullstack-dev", "blocked")
        self.assertIn("Usage gate blocked antigravity", out)
        self.assertEqual(checks, [["--provider", "antigravity", "--model", "gemini-4-neon-high",
                                   "--role", "fullstack-dev"]])

    def test_a_claude_allow_is_still_cached_and_an_antigravity_allow_is_not(self):
        with mock.patch.dict(os.environ, {"USAGE_GATE_STATE": self.tmp.name}):
            self.hook.remember_allow("claude", None, {"verdict": "allowed"})
            self.assertIsNotNone(self.hook.cached_allow("claude", None))
            self.hook.remember_allow("antigravity", "gemini-4-neon-high", {"verdict": "allowed"})
            self.assertIsNone(self.hook.cached_allow("antigravity", "gemini-4-neon-high"))


if __name__ == "__main__":
    unittest.main()
