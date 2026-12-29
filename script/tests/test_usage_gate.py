import contextlib, importlib.util, io, json, os, shutil, subprocess, sys, tempfile, threading, time, unittest
from datetime import timezone
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import asdf_pin  # noqa: E402

asdf_pin.pin()  # before any test sets HOME
os.environ.setdefault("USAGE_GATE_ORCA", "false")  # tests never read real Orca accounts
_CONFIG_DIR = tempfile.mkdtemp()  # the committed grok pause is date bound; every other case runs without it
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "usage-gate.config.json")) as _f:
    _config = {key: value for key, value in json.load(_f).items() if key != "pauses"}
with open(_CONFIG_DIR + "/usage-gate.config.json", "w") as _f:
    json.dump(_config, _f)
os.environ["USAGE_GATE_CONFIG"] = _CONFIG_DIR + "/usage-gate.config.json"
os.environ["USAGE_GATE_FLEET_PAUSES"] = _CONFIG_DIR + "/no-fleet-pauses.json"
os.environ["USAGE_GATE_RUNTIME_PAUSES"] = _CONFIG_DIR + "/no-runtime-pauses.json"
os.environ["USAGE_GATE_CLAUDE_POOLS"] = _CONFIG_DIR + "/no-claude-pools.json"

spec = importlib.util.spec_from_file_location("ug", os.path.join(os.path.dirname(__file__), "..", "usage-gate.py"))
ug = importlib.util.module_from_spec(spec); spec.loader.exec_module(ug)
NO_CURSOR = "/nonexistent/cursor-summary.json"
ug.READERS["antigravity"] = lambda: None  # tests never query the local server
ug.antigravity_models = lambda: None  # tests never run the Antigravity CLI
ug.BANNER_FILE = "/nonexistent/antigravity-banner.json"  # tests never read real banners
ug.refresh_reading = lambda provider: None  # isolate provider refresh transport in legacy unit cases
ug.CURSOR_SUMMARY = NO_CURSOR  # tests never reach the network
ug.GROK_BLOCK_FILE = _CONFIG_DIR + "/grok-exhausted.json"  # a live Grok block on this host never leaks in
os.environ["FLEET_PULL_CONFIG"] = _CONFIG_DIR + "/fleet-pull.json"  # nor this host's grok_hosts
cached_live_workers = ug.live_workers


def real_live_workers(provider, host=None):
    ug.ACTIVE_WORKERS.clear()  # each case reads its own worker list
    return cached_live_workers(provider, host)


ug.live_workers = lambda provider: []  # tests never run orca; the running count cases patch this
real_active_pause = ug.active_pause
ug.active_pause = lambda provider, model, now: None  # the committed grok pause must not leak into other cases


def rows(n, model="sonnet"):
    """n running worker rows (None: orca could not say)."""
    return None if n is None else [{"agent": "claude", "model": model} for _ in range(n)]
ug.CONFIG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "usage-gate.config.json")
ug.grok_cli_here = lambda: True  # tests decide Grok CLI presence; a CI runner has none (#2539)
NOW = 1_000_000_000.0
FUT = NOW + 86400
D = lambda pct, resets=FUT: {"pct": pct, "resets_at": resets}
REVIEWER_CHAIN = [{"provider": "other", "model": "gpt-6.1-sol", "effort": "medium"},
                  {"provider": "grok", "model": "grok-4.7"},
                  {"provider": "antigravity", "model": "gemini-3.8-flash"}]


class Antigravity(unittest.TestCase):
    def setUp(self):
        patcher = mock.patch.object(ug, "live_workers", return_value=rows(0))
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_flash_uses_its_own_live_quota_instead_of_exhausted_neon(self):
        # Redacted GetUserStatus projection: zero remaining is omitted by protobuf.
        payload = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": "Gemini 4 Neon (Medium)",
             "quotaInfo": {"resetTime": "2026-11-02T07:12:32Z"}},
            {"label": "Gemini 3.8 Flash (High)",
             "quotaInfo": {"remainingFraction": 0.9889657,
                           "resetTime": "2026-10-29T19:29:49Z"}},
            {"label": "Claude Sonnet 5.5 (High)",
             "quotaInfo": {"remainingFraction": 1,
                           "resetTime": "2026-10-29T19:59:15Z"}}]}}}
        with mock.patch.dict(ug.READERS, {"antigravity": lambda: ug.antigravity_reading(fetch=lambda: payload)}), \
                mock.patch.object(ug.time, "time", return_value=ug.epoch("2026-10-29T12:00:00Z")):
            for model, status, used, reset in [
                ("gemini-3.8-flash", 0, 1.10343, "2026-10-29T19:29:49Z"),
                ("gemini-4-neon-low", 3, 100, "2026-11-02T07:12:32Z"),
                ("gemini-3.1-pro-high", 3, 100, "2026-11-02T07:12:32Z"),
                ("claude-sonnet-5-5-high", 0, 0, "2026-10-29T19:59:15Z")]:
                with self.subTest(model=model), contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(ug.main(["check", "--provider", "antigravity", "--model", model]), status)
                    row = json.loads(out.getvalue())
                    self.assertEqual((row["weekly_used"], row["resets_at"]), (used, ug.epoch(reset)))

    def test_neon_labels_map_to_pro_pool_and_retired_argon_is_ignored(self):
        for name in ("Gemini 4 Neon (High)", "gemini-4-neon-medium"):
            self.assertEqual(ug.antigravity_pool(name), "gemini-pro", name)
        self.assertIsNone(ug.antigravity_pool("Gemini 4 Argon (Medium)"))
        payload = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": "Gemini 4 Argon (Medium)", "quotaInfo": {"resetTime": "2026-12-03T15:21:00Z"}},
            {"label": "Gemini 4 Neon (High)", "quotaInfo": {"remainingFraction": 0.6,
                                                            "resetTime": "2026-12-10T00:00:00Z"}}]}}}
        pools = ug.antigravity_pools(fetch=lambda: payload)
        self.assertEqual(set(pools), {"gemini-pro"})
        self.assertAlmostEqual(pools["gemini-pro"]["pct"], 40)

    def test_strong_models_name_neon_not_argon(self):
        cfg = json.load(open(os.path.join(os.path.dirname(ug.__file__), "usage-gate.config.json")))
        self.assertIn("neon", cfg["strong_models"])
        self.assertNotIn("argon", cfg["strong_models"])

    def test_reads_model_pools_with_shared_quota(self):
        payload = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": label, "quotaInfo": {"remainingFraction": remaining,
                                           "resetTime": "2026-10-20T01:49:00Z"}}
            for label, remaining in [("Claude Sonnet", .5), ("GPT-OSS 120B", .5),
                                     ("Gemini Flash", .98), ("Other", 0)]
        ]}}}
        readings = ug.antigravity_reading(fetch=lambda: payload)
        self.assertEqual(set(readings), {"claude", "gemini-flash"})
        self.assertEqual(readings["claude"]["pct"], 50)
        self.assertAlmostEqual(readings["gemini-flash"]["pct"], 2)
        self.assertEqual(readings["claude"]["resets_at"], ug.epoch("2026-10-20T01:49:00Z"))

    def test_exhausted_pool_omits_remaining_fraction(self):
        payload = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": "Claude Opus", "quotaInfo": {"resetTime": "2026-10-28T05:51:14Z"}},
            {"label": "Gemini Flash", "quotaInfo": {"remainingFraction": 1,
                                                    "resetTime": "2026-10-22T08:26:09Z"}}]}}}
        readings = ug.antigravity_reading(fetch=lambda: payload)
        self.assertEqual(readings["claude"]["pct"], 100)
        self.assertEqual(readings["gemini-flash"]["pct"], 0)

    def test_default_check_uses_flash_even_when_pro_is_exhausted(self):
        pools = {"gemini-flash": {"pct": 2, "resets_at": FUT, "observed_at": NOW},
                 "gemini-pro": {"pct": 100, "resets_at": FUT, "observed_at": NOW}}
        with mock.patch.dict(ug.READERS, {"antigravity": lambda: pools}), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                mock.patch.object(ug.time, "time", return_value=NOW):
            self.assertEqual(ug.main(["check", "--provider", "antigravity"]), 0)
        self.assertEqual(json.loads(out.getvalue())["weekly_used"], 2)

    def test_check_selects_model_pool_and_blocks_at_ceiling(self):
        pools = {"claude": {"pct": 95, "resets_at": FUT, "observed_at": NOW},
                 "gemini-flash": {"pct": 2, "resets_at": FUT, "observed_at": NOW}}
        with mock.patch.dict(ug.READERS, {"antigravity": lambda: pools}), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            for model, status in [("claude-sonnet", 3), ("gpt-oss-120b", 3),
                                  ("gemini-flash", 0), (None, 0), ("unknown", 0)]:
                with self.subTest(model=model), contextlib.redirect_stdout(io.StringIO()) as out:
                    args = ["check", "--provider", "antigravity"]
                    self.assertEqual(ug.main(args + (["--model", model] if model else [])), status)
                    detail = json.loads(out.getvalue())
                    self.assertNotIn("today_used", detail)
            pools["claude"]["pct"] = 94.99
            self.assertEqual(ug.run("antigravity", None, 95, now=NOW, model="claude-sonnet")["verdict"], "allowed")

    def test_missing_server_timeout_and_bad_payload_have_no_reading(self):
        with mock.patch.object(ug.subprocess, "run", return_value=mock.Mock(stdout="")):
            self.assertIsNone(ug.antigravity_reading())
        for payload in (None, {}, {"userStatus": []}):
            self.assertIsNone(ug.antigravity_reading(fetch=lambda: payload))
        def timeout():
            raise TimeoutError()
        self.assertIsNone(ug.antigravity_reading(fetch=timeout))
        with mock.patch.dict(ug.READERS, {"antigravity": lambda: None}), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ug.main(["check", "--provider", "antigravity"]), 0)

    def test_lsof_falls_back_to_usr_sbin_when_missing_from_path(self):
        import urllib.request
        processes = mock.Mock(stdout="123 /Applications/Antigravity.app/Contents/Resources/bin/language_server --csrf_token synthetic\n")
        ports = mock.Mock(stdout="server 123 TCP 127.0.0.1:12345 (LISTEN)")
        calls = []

        def run(argv, **_kwargs):
            calls.append(argv)
            return processes if argv[0] == "ps" else ports

        real_access = os.access

        def access(path, mode):
            if path == "/usr/sbin/lsof":
                return True
            return real_access(path, mode)

        with mock.patch.object(ug.subprocess, "run", side_effect=run), \
                mock.patch.object(ug.shutil, "which", return_value=None), \
                mock.patch.object(ug.os, "access", side_effect=access), \
                mock.patch.object(urllib.request, "build_opener") as build:
            build.return_value.open.side_effect = TimeoutError()
            self.assertIsNone(ug.antigravity_reading())
        self.assertEqual(calls[1][0], "/usr/sbin/lsof")

    def test_transport_timeout_or_bad_json_produces_no_reading(self):
        import urllib.request
        processes = mock.Mock(stdout="123 language_server_macos_arm --csrf_token synthetic")
        ports = mock.Mock(stdout="server 123 TCP 127.0.0.1:12345 (LISTEN)")
        for error in (TimeoutError(), ValueError("bad JSON")):
            with mock.patch.object(ug.subprocess, "run", side_effect=[processes, ports]), \
                    mock.patch.object(urllib.request, "build_opener") as build:
                build.return_value.open.side_effect = error
                self.assertIsNone(ug.antigravity_reading())

    def test_picker_uses_candidate_model_pool(self):
        pools = {"claude": {"pct": 95, "resets_at": FUT, "observed_at": NOW},
                 "gemini-flash": {"pct": 2, "resets_at": FUT, "observed_at": NOW}}
        chain = [{"provider": "antigravity", "model": model}
                 for model in ("claude-sonnet", "gemini-flash")]
        with tempfile.TemporaryDirectory() as t, \
                mock.patch.dict(ug.READERS, {"antigravity": lambda: pools}), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            path = t + "/presets.json"
            with open(path, "w") as f:
                json.dump({"roles": {"dev": {"chain": chain}}}, f)
            with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}):
                result = ug.pick("dev", None, None, 95, 1)
        self.assertEqual(result["selected"]["model"], "gemini-flash")
        self.assertEqual([c["verdict"] for c in result["candidates"]], ["blocked", "allowed"])

    def test_reviewer_falls_back_to_qa_sdet_chain_with_gemini(self):
        with tempfile.TemporaryDirectory() as t:
            path = t + "/presets.json"
            with open(path, "w") as f:
                json.dump(json.load(open(os.path.join(os.path.dirname(__file__), "../../.orca/presets.json")))
                          | {"roles": {k: v for k, v in json.load(open(os.path.join(
                              os.path.dirname(__file__), "../../.orca/presets.json")))["roles"].items()
                              if k != "reviewer"}}, f)
            with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}):
                chain, _ = ug.role_chain("reviewer")
        self.assertIn({"provider": "antigravity", "model": "gemini-4-neon-high"}, chain)

    def test_show_lists_three_pools_with_local_resets(self):
        pools = {"claude": {"pct": 50, "resets_at": FUT, "observed_at": NOW},
                 "gemini-flash": {"pct": 2, "resets_at": FUT, "observed_at": NOW},
                 "gemini-pro": {"pct": 100, "resets_at": FUT, "observed_at": NOW}}
        with mock.patch.dict(ug.READERS, {"antigravity": lambda: pools}), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(ug.main(["show", "--provider", "antigravity"]), 0)
        for pool, pct in (("claude", "50"), ("gemini-flash", "2"), ("gemini-pro", "100")):
            lines = [line for line in out.getvalue().splitlines() if line.startswith("antigravity/" + pool)]
            self.assertEqual(len(lines), 1)
            self.assertIn(pct, lines[0])
            self.assertIn(ug.local(FUT), lines[0])


class Decide(unittest.TestCase):
    def go(self, reading, state, today="d1"):
        return ug.decide(reading, state, today, NOW, 12, 95)

    def test_first_reading_sets_baseline_and_allows(self):
        v, d, st = self.go(D(40), None)
        self.assertEqual((v, d["today_used"], st["baseline"]), ("allowed", 0.0, 40))

    def test_daily_cap_is_only_a_pacing_hint(self):
        v, d, _ = self.go(D(52), {"v": ug.STATE_VERSION, "date": "d1", "baseline": 40, "resets_at": FUT})
        self.assertEqual((v, d["note"]), ("allowed", "pacing: prefer a lighter model"))

    def test_allows_below_cap(self):
        v, _, _ = self.go(D(51.9), {"v": ug.STATE_VERSION, "date": "d1", "baseline": 40, "resets_at": FUT})
        self.assertEqual(v, "allowed")

    def test_new_day_resets_baseline(self):
        v, d, st = self.go(D(70), {"v": ug.STATE_VERSION, "date": "d0", "baseline": 40, "resets_at": FUT})
        self.assertEqual((v, st["baseline"], st["date"]), ("allowed", 70, "d1"))

    def test_weekly_ceiling_blocks_even_under_cap(self):
        v, d, _ = self.go(D(96), {"v": ug.STATE_VERSION, "date": "d1", "baseline": 95, "resets_at": FUT})
        self.assertEqual((v, d["reason"]), ("blocked", "weekly ceiling"))

    def test_week_rollover_counts_from_zero(self):
        v, d, _ = self.go(D(3, FUT + 604800), {"v": ug.STATE_VERSION, "date": "d1", "baseline": 90, "resets_at": FUT})
        self.assertEqual((v, d["today_used"]), ("allowed", 3.0))

    def test_expired_reading_is_zero(self):
        v, d, _ = self.go(D(99, NOW - 5), {"v": ug.STATE_VERSION, "date": "d1", "baseline": 90, "resets_at": NOW - 5})
        self.assertEqual((v, d["reason"]), ("unknown", "stale or expired reading"))

    def test_resets_at_jitter_is_the_same_week(self):
        v, d, st = self.go(D(40, FUT + 1), {"v": ug.STATE_VERSION, "date": "d1", "baseline": 38, "resets_at": FUT})
        self.assertEqual((v, d["today_used"], st["baseline"]), ("allowed", 2.0, 38))

    def test_no_reading_is_unknown(self):
        self.assertEqual(self.go(None, None)[0], "unknown")


class Main(unittest.TestCase):
    def test_an_unknown_provider_is_a_usage_error(self):
        # #2640: Copilot is retired, so --provider copilot is rejected like any other unknown provider
        for name in ("made-up", "copilot"):
            with self.subTest(name), contextlib.redirect_stdout(io.StringIO()), \
                    contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit) as exit_:
                ug.main(["check", "--provider", name])
            self.assertEqual(exit_.exception.code, 2)
            self.assertIn("invalid choice", err.getvalue())

    def test_antigravity_with_no_reading_is_allowed_and_claude_with_none_is_refused(self):
        # Owner 2026-11-12 and 2026-11-13: Antigravity starts with no quota reading and stops at the first
        # quota or sign-in error. Claude with no reading and no usable last good one is blocked.
        for name, expected, verdict in (("antigravity", 0, "allowed"), ("claude", 4, "unknown")):
            with self.subTest(name), tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                    mock.patch.dict(ug.READERS, {"claude": lambda: None}), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(ug.main(["check", "--provider", name]), expected)
            row = json.loads(out.getvalue())
            self.assertEqual(row["verdict"], verdict)
            self.assertEqual("note" in row, name == "antigravity")

    def test_check_and_pick_agree_that_antigravity_with_no_reading_is_allowed(self):
        with contextlib.redirect_stdout(io.StringIO()):
            check = ug.main(["check", "--provider", "antigravity", "--model", "gemini-3.8-flash"])
        row = ug.run("antigravity", None, None, model="gemini-3.8-flash")
        self.assertEqual((check, row["verdict"]), (0, "allowed"))
        with mock.patch.object(ug, "role_chain", return_value=(
                [{"provider": "antigravity", "model": "gemini-3.8-flash"}], False)), \
                mock.patch.object(ug, "is_builder_role", return_value=False):
            chosen = ug.pick("release-manager", None, None, None, None)["selected"]
        self.assertEqual((chosen["provider"], chosen["verdict"]), ("antigravity", "allowed"))

    def test_antigravity_blocked_still_exits_3(self):
        with mock.patch.object(ug, "run", return_value={"provider": "antigravity", "verdict": "blocked"}), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ug.main(["check", "--provider", "antigravity"]), 3)

    def test_check_without_provider_fails_closed_on_unknown_and_mixed_verdicts(self):
        cases = [
            ({"claude": "unknown", "cursor": "unknown", "antigravity": "unknown"}, 4),
            ({"claude": "blocked", "cursor": "unknown", "antigravity": "unknown"}, 4),
            ({"claude": "blocked", "cursor": "blocked", "antigravity": "blocked"}, 3),
            ({"claude": "unknown", "cursor": "allowed", "antigravity": "blocked"}, 0),
        ]
        for verdicts, expected in cases:
            with self.subTest(verdicts=verdicts), \
                    mock.patch.object(ug, "run", side_effect=lambda name, *a, **k: {"provider": name, "verdict": verdicts[name]}), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(ug.main(["check"]), expected)


class Fresh(unittest.TestCase):
    def test_old_reading_past_its_reset_is_no_reading(self):
        old = {"pct": 99.0, "resets_at": NOW - 5, "observed_at": NOW - ug.MAX_AGE - 1}
        self.assertIsNone(ug.fresh(old, NOW))

    def test_old_reading_before_its_reset_is_kept_as_stale(self):
        old = {"pct": 99.0, "resets_at": FUT, "observed_at": NOW - ug.MAX_AGE - 1}
        self.assertIsNone(ug.fresh(old, NOW))

    def test_recent_reading_is_kept_whatever_its_timestamp_format(self):
        for at in (NOW - 60, "2001-09-09T01:45:40.000Z"):  # epoch seconds (claude) or ISO
            self.assertEqual(ug.fresh({"pct": 5.0, "observed_at": at}, NOW)["pct"], 5.0, at)

    def test_reading_from_the_far_future_is_no_reading(self):
        for at in (NOW * 1000, NOW + ug.MAX_AGE + 1):  # a millisecond epoch, or a badly skewed clock
            self.assertIsNone(ug.fresh({"pct": 5.0, "observed_at": at}, NOW), at)

    def test_reading_of_unknown_age_is_no_reading(self):
        for at in (None, "x"):
            self.assertIsNone(ug.fresh({"pct": 5.0, "observed_at": at}, NOW), at)


class StaleReading(unittest.TestCase):
    """Weekly usage cannot fall before the reset, so an old reading still counts against the ceiling."""

    def check(self, reading):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: reading}), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stdout(io.StringIO()):
            return ug.main(["check", "--provider", "claude"])

    def test_stale_reading_at_ceiling_before_reset_blocks(self):
        self.assertEqual(self.check({"pct": 99.0, "resets_at": FUT, "observed_at": NOW - ug.MAX_AGE - 1}), 4)

    def test_stale_reading_past_reset_is_unknown(self):
        self.assertEqual(self.check({"pct": 99.0, "resets_at": NOW - 5, "observed_at": NOW - ug.MAX_AGE - 1}), 4)

    def test_stale_reading_under_ceiling_is_unknown_for_the_daily_cap(self):
        self.assertEqual(self.check({"pct": 50.0, "resets_at": FUT, "observed_at": NOW - ug.MAX_AGE - 1}), 4)


class Readers(unittest.TestCase):
    def test_claude_reads_seven_day(self):
        with tempfile.TemporaryDirectory() as t:
            p = t + "/c.json"
            json.dump({"seven_day": {"used_percentage": 21.5, "resets_at": 7}}, open(p, "w"))
            self.assertEqual(ug.claude_reading(p)["pct"], 21.5)
            self.assertIsNone(ug.claude_reading(t + "/missing.json"))


def orca_accounts(active_pct, others=(), managed=True, active_id="aaaaaaaa-1", active_status="ok", other_status="ok"):
    """An `orca account list --json` receipt with a Claude weekly reading per account."""
    week = lambda pct, status="ok": {"weekly": {"usedPercent": pct, "resetsAt": int(FUT * 1000)}, "status": status}
    return json.dumps({"ok": True, "result": {
        "claude": {"accounts": [{"id": active_id}] if managed else [], "activeAccountId": active_id},
        "rateLimits": {"claude": {**week(active_pct, active_status), "updatedAt": int(NOW * 1000)},
                       "inactiveClaudeAccounts": [{"accountId": i, "rateLimits": week(p, other_status)} for i, p in others]}}})


def claude_ceiling_95():
    """Patch the gate config to the old Claude ceiling for fixtures built around 95 (the shipped value is 99)."""
    with open(os.path.join(HERE, "..", "usage-gate.config.json")) as f:
        config = json.load(f)
    config["ceilings"]["claude"] = 95
    handle = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
    json.dump(config, handle)
    handle.close()
    os.chmod(handle.name, 0o600)
    patcher = mock.patch.object(ug, "CONFIG", handle.name)
    patcher.stop = (lambda stop=patcher.stop, name=handle.name: (stop(), os.unlink(name))[0])
    return patcher


class OrcaAccounts(unittest.TestCase):
    """Issue 1103: the Claude reading follows the Orca active account. Issue 1529: it switches only when that account has run out. Owner 2026-11-29: or when it reaches the Claude ceiling (99)."""
    def gate(self, listing, select_code=0):
        calls = []

        def fake(args, **kwargs):
            calls.append(args)
            if args[1:3] == ["account", "list"]:
                if isinstance(listing, Exception):
                    raise listing
                return mock.Mock(returncode=0, stdout=listing)
            return mock.Mock(returncode=select_code, stdout="")
        patches = [mock.patch.object(ug, "ORCA", "orca"), mock.patch.object(ug.subprocess, "run", fake),
                   mock.patch.object(ug.time, "time", return_value=NOW),
                   mock.patch.object(ug, "live_workers", return_value=rows(0)),
                   mock.patch.object(ug, "STATE", tempfile.mkdtemp())]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        return calls

    def test_no_managed_accounts_keeps_the_old_reading(self):
        self.gate(orca_accounts(99, managed=False))
        self.assertIsNone(ug.claude_reading())
        self.assertIsNone(ug.claude_switch())

    def test_reading_is_the_active_account(self):
        self.gate(orca_accounts(42, [("bbbbbbbb-2", 5)]))
        self.assertEqual(ug.claude_reading()["pct"], 42)

    def selects(self, calls):
        return [c for c in calls if c[1:3] == ["account", "select"]]

    def test_active_at_98_percent_does_not_switch(self):
        calls = self.gate(orca_accounts(98, [("bbbbbbbb-2", 10)]))
        result = ug.run("claude", 100, None, now=NOW)
        self.assertFalse(self.selects(calls))
        self.assertEqual((result["verdict"], result["weekly_used"]), ("allowed", 98))

    def test_active_at_99_percent_switches_to_the_other_account(self):
        calls = self.gate(orca_accounts(99, [("bbbbbbbb-2", 10)]))
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            result = ug.run("claude", 100, None, now=NOW)  # the 99 comes from the config
        self.assertIn(["orca", "account", "select", "--agent", "claude", "--account", "bbbbbbbb-2"], calls)
        self.assertEqual((result["verdict"], result["weekly_used"]), ("allowed", 10))
        self.assertIn("aaaaaaaa reached the ceiling", err.getvalue())

    def test_switch_picks_the_least_used_account_under_the_ceiling(self):
        calls = self.gate(orca_accounts(99, [("bbbbbbbb-2", 99), ("cccccccc-3", 30), ("dddddddd-4", 10)]))
        with contextlib.redirect_stderr(io.StringIO()):
            ug.run("claude", 100, None, now=NOW)
        self.assertEqual(self.selects(calls), [["orca", "account", "select", "--agent", "claude", "--account", "dddddddd-4"]])

    def test_both_accounts_at_99_percent_block_without_switching(self):
        calls = self.gate(orca_accounts(99, [("bbbbbbbb-2", 99)]))
        result = ug.run("claude", 100, None, now=NOW)
        self.assertEqual(result["verdict"], "blocked")
        self.assertFalse(self.selects(calls))

    def test_the_reserve_never_switches(self):
        calls = self.gate(orca_accounts(97, [("bbbbbbbb-2", 10)]))
        with mock.patch.object(ug, "live_workers", return_value=rows(2)):
            result = ug.run("claude", 100, None, now=NOW)
        self.assertFalse(self.selects(calls))
        self.assertEqual(result["verdict"], "blocked")  # 97 plus the reserve of 2 reaches 99

    def test_active_at_100_percent_switches_to_an_account_not_run_out(self):
        calls = self.gate(orca_accounts(100, [("bbbbbbbb-2", 100), ("cccccccc-3", 30), ("dddddddd-4", 10)]))
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            result = ug.run("claude", 100, 95, now=NOW)
        self.assertIn(["orca", "account", "select", "--agent", "claude", "--account", "dddddddd-4"], calls)
        self.assertEqual((result["verdict"], result["weekly_used"]), ("allowed", 10))
        self.assertIn("aaaaaaaa reached the ceiling or ran out", err.getvalue())

    def test_active_rate_limited_below_100_switches(self):
        calls = self.gate(orca_accounts(60, [("bbbbbbbb-2", 10)], active_status="rate_limited"))
        with contextlib.redirect_stderr(io.StringIO()):
            ug.run("claude", 100, 95, now=NOW)
        self.assertIn(["orca", "account", "select", "--agent", "claude", "--account", "bbbbbbbb-2"], calls)

    def test_rate_limited_other_account_is_not_picked(self):
        calls = self.gate(orca_accounts(100, [("bbbbbbbb-2", 10)], other_status="rate_limited"))
        ug.run("claude", 100, 95, now=NOW)
        self.assertFalse([c for c in calls if c[1:3] == ["account", "select"]])

    def blocked_without_select(self, calls):
        result = ug.run("claude", 100, 95, now=NOW)
        self.assertEqual(result["verdict"], "blocked")
        self.assertFalse([c for c in calls if c[1:3] == ["account", "select"]])

    def test_active_rate_limited_below_ceiling_blocks_when_others_ran_out(self):
        self.blocked_without_select(self.gate(orca_accounts(60, [("bbbbbbbb-2", 100)], active_status="rate_limited")))

    def test_active_and_other_rate_limited_below_ceiling_block(self):
        self.blocked_without_select(self.gate(orca_accounts(
            60, [("bbbbbbbb-2", 10)], active_status="rate_limited", other_status="rate_limited")))

    def test_active_rate_limited_without_percent_blocks_despite_cached_reading(self):
        self.gate(orca_accounts(50, [("bbbbbbbb-2", 100)]))
        ug.claude_reading()  # caches the 50% reading
        limited = json.loads(orca_accounts(50, [("bbbbbbbb-2", 100)], active_status="rate_limited"))
        del limited["result"]["rateLimits"]["claude"]["weekly"]["usedPercent"]
        calls = self.gate(json.dumps(limited))
        self.blocked_without_select(calls)

    def test_active_rate_limited_without_percent_or_cache_blocks(self):
        limited = json.loads(orca_accounts(50, [("bbbbbbbb-2", 100)], active_status="rate_limited"))
        del limited["result"]["rateLimits"]["claude"]["weekly"]["usedPercent"]
        self.blocked_without_select(self.gate(json.dumps(limited)))

    def test_combined_headroom_skips_rate_limited_accounts(self):
        self.gate(orca_accounts(60, [("bbbbbbbb-2", 10)], active_status="rate_limited", other_status="rate_limited"))
        self.assertEqual(ug.claude_combined(95, 0.0, NOW)["headroom"], 0.0)

    def test_every_account_run_out_does_not_switch(self):
        calls = self.gate(orca_accounts(100, [("bbbbbbbb-2", 100)]))
        result = ug.run("claude", 100, 95, now=NOW)
        self.assertEqual(result["verdict"], "blocked")
        self.assertFalse([c for c in calls if c[1:3] == ["account", "select"]])

    def test_both_over_the_ceiling_but_not_run_out_is_blocked_without_switching(self):
        calls = self.gate(orca_accounts(97, [("bbbbbbbb-2", 96)]))
        result = ug.run("claude", 100, 95, now=NOW)
        self.assertEqual(result["verdict"], "blocked")
        self.assertFalse([c for c in calls if c[1:3] == ["account", "select"]])

    def test_orca_call_fails_keeps_the_old_reading(self):
        calls = self.gate(OSError("no orca"))
        self.assertIsNone(ug.claude_reading())
        self.assertIsNone(ug.claude_switch())
        self.assertFalse([c for c in calls if c[1:3] == ["account", "select"]])


class Reserve(unittest.TestCase):
    """Room held back for workers already running."""

    def go(self, reading, state, reserve):
        return ug.decide(reading, state, "d1", NOW, 12, 95, reserve)

    ST = {"v": ug.STATE_VERSION, "date": "d1", "baseline": 40, "resets_at": FUT}

    def test_reserve_lowers_the_cap_for_new_starts(self):
        self.assertEqual(self.go(D(50.9), self.ST, 1)[0], "allowed")
        v, d, _ = self.go(D(51), self.ST, 1)       # 11 spent + 1 reserved = 12
        self.assertEqual((v, d["note"], d["reserve"]), ("allowed", "pacing: prefer a lighter model", 1))

    def test_reserve_lowers_the_ceiling_too(self):
        st = {"v": ug.STATE_VERSION, "date": "d1", "baseline": 90, "resets_at": FUT}
        self.assertEqual(self.go(D(93), st, 1)[0], "allowed")
        self.assertEqual(self.go(D(94), st, 1)[1]["reason"], "weekly ceiling")

    def test_no_running_workers_keeps_the_plain_cap(self):
        self.assertEqual(self.go(D(51.9), self.ST, 0)[0], "allowed")

    def run_with(self, running, per_worker=1.0, pct=50.0):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: {"pct": pct, "resets_at": FUT, "observed_at": NOW}}), \
                mock.patch.object(ug, "live_workers", return_value=rows(running)), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            ug.json.dump({"v": ug.STATE_VERSION, "date": ug.datetime.fromtimestamp(NOW).strftime("%Y-%m-%d"), "baseline": 40,
                          "resets_at": FUT}, open(t + "/claude.json", "w"))
            return ug.run("claude", 12, 95, per_worker=per_worker)

    def test_each_running_worker_reserves_its_share(self):
        self.assertEqual(self.run_with(1)["verdict"], "allowed")       # 10 + 1 < 12
        self.assertEqual(self.run_with(2)["verdict"], "allowed")       # 10 + 2 >= 12
        self.assertEqual(self.run_with(1, per_worker=2.0)["verdict"], "allowed")

    def test_orca_unavailable_counts_as_no_running_workers(self):
        r = self.run_with(None)
        self.assertEqual((r["verdict"], r["reserve"], r["running"]), ("allowed", 0.0, None))

    def test_running_workers_counts_active_terminals_of_one_provider(self):
        rows = [{"projection": {"provider": {"id": p}, "liveness": {"verdict": "live"}}}
                for p in ("claude", "cursor", "claude")]
        def out(args, **kwargs):
            result = {"runs": [{"id": "run_a"}]} if "run-list" in args else {"workers": rows}
            return mock.Mock(stdout=json.dumps({"result": result}))
        with mock.patch.object(ug, "live_workers", real_live_workers), \
                mock.patch.object(ug.subprocess, "run", side_effect=out):
            self.assertEqual((ug.running_workers("claude"), ug.running_workers("cursor")), (2, 1))
        with mock.patch.object(ug, "live_workers", real_live_workers), \
                mock.patch.object(ug.subprocess, "run", side_effect=FileNotFoundError):
            self.assertIsNone(ug.running_workers("claude"))

    def workers(self, listed):
        def out(args, **kwargs):
            if "worker-list" not in args:
                raise FileNotFoundError("not a worker list")
            result = {"workers": listed, "scope": {"source": "all"}}
            return mock.Mock(stdout=json.dumps({"ok": True, "result": result}), returncode=0)
        return mock.patch.object(ug.subprocess, "run", side_effect=out)

    def test_a_claude_sonnet_row_shows_one_running_claude_worker(self):
        listed = [{"agent": "claude/sonnet", "liveness": "live"}]
        with tempfile.TemporaryDirectory() as state, \
                mock.patch.object(ug, "STATE", state), \
                mock.patch.dict(ug.READERS, {"claude": lambda: {"pct": 10.0, "resets_at": FUT, "observed_at": NOW}}), \
                mock.patch.object(ug, "live_workers", real_live_workers), \
                self.workers(listed), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(ug.main(["show", "--provider", "claude", "--json"]), 0)
        self.assertEqual(json.loads(out.getvalue())["running"], 1)

    def test_a_family_slash_model_row_counts_only_for_that_family(self):
        listed = [{"agent": "grok/grok-4.7", "liveness": "live"},
                  {"agent": "cursor/composer-2.5", "liveness": "live"},
                  {"agent": "antigravity/gemini-3.8-flash", "liveness": "live"}]
        with mock.patch.object(ug, "live_workers", real_live_workers), self.workers(listed):
            self.assertEqual((ug.running_workers("grok"), ug.running_workers("cursor"),
                              ug.running_workers("antigravity"), ug.running_workers("claude")), (1, 1, 1, 0))


class ActiveWorkers1199(unittest.TestCase):
    """One --terminal-state active list call serves every provider in the process."""

    def setUp(self):
        ug.ACTIVE_WORKERS.clear()
        self.addCleanup(ug.ACTIVE_WORKERS.clear)
        self.rows = [{"agent": "claude", "liveness": "live"}, {"agent": "grok", "liveness": "live"},
                     {"agent": "claude", "liveness": "exited"}]

    def serve(self, source):
        calls = []

        def out(args, **kwargs):
            calls.append(args)
            if "run-list" in args:
                return mock.Mock(stdout=json.dumps({"result": {"runs": [{"id": "run_a"}, {"id": "run_b"}]}}))
            return mock.Mock(stdout=json.dumps({"result": {"workers": self.rows, "scope": {"source": source}}}))
        return calls, mock.patch.object(ug.subprocess, "run", side_effect=out)

    def test_one_call_counts_every_provider(self):
        calls, patched = self.serve("all")
        with patched:
            counts = [len(cached_live_workers(p)) for p in ("claude", "grok", "cursor")]
        self.assertEqual(counts, [1, 1, 0])
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][calls[0].index("--terminal-state") + 1], "active")
        self.assertNotIn("--run", calls[0])

    def test_a_list_that_is_not_every_run_falls_back_to_each_run_with_active_only(self):
        calls, patched = self.serve("flag")
        with patched:
            self.assertEqual(len(cached_live_workers("claude")), 2)  # one live row from each of two Runs
        per_run = [c for c in calls if "--run" in c]
        self.assertEqual(len(per_run), 2)
        self.assertTrue(all(c[c.index("--terminal-state") + 1] == "active" for c in per_run))


class DayStart(unittest.TestCase):
    """'Today' counts from the start of the local day, not from the first check."""

    def go(self, reading, day_start):
        return ug.decide(reading, None, "d1", NOW, 12, 95, 0.0, day_start)

    def test_first_check_late_in_the_day_still_counts_the_morning(self):
        v, d, st = self.go(D(60), D(45))
        self.assertEqual((v, d["today_used"], st["baseline"]), ("allowed", 15.0, 45))

    def test_week_reset_since_the_day_start_counts_from_zero(self):
        v, d, _ = self.go(D(13, FUT + 604800), D(80, FUT))   # weekly reset at noon: week = today
        self.assertEqual((v, d["today_used"]), ("allowed", 13.0))

    def test_a_week_that_began_today_started_from_zero(self):
        mid = NOW - 3600
        began_today = {"pct": 13.0, "resets_at": mid + 3600 + 604800 - 1800}      # reset - 7 days = 30 min after midnight
        self.assertEqual(ug.start_of_day(began_today, "claude", mid), {"pct": 0.0, "resets_at": began_today["resets_at"]})
        older = {"pct": 13.0, "resets_at": mid + 604800 - 1}                       # began 1 s before midnight
        with mock.patch.dict(ug.DAY_START, {"claude": lambda m: "from logs"}):
            self.assertEqual(ug.start_of_day(older, "claude", mid), "from logs")
        self.assertIsNone(ug.start_of_day(older, "antigravity", mid))

    def test_no_day_start_falls_back_to_the_first_check(self):
        self.assertEqual(self.go(D(60), None)[1]["today_used"], 0.0)

    def test_a_day_start_never_exceeds_the_reading(self):
        self.assertEqual(self.go(D(40), D(50))[1]["today_used"], 0.0)

    def test_blocked_until_is_local_midnight_for_the_daily_cap_and_the_reset_for_the_ceiling(self):
        mid = ug.next_midnight(NOW)
        self.assertEqual(ug.blocked_until({"reason": "daily cap", "resets_at": FUT + 9 * 86400}, NOW), mid)
        self.assertEqual(ug.blocked_until({"reason": "daily cap", "resets_at": NOW + 60}, NOW), mid)
        self.assertEqual(ug.blocked_until({"reason": "weekly ceiling", "resets_at": FUT}, NOW), FUT)
        self.assertGreater(mid, NOW)
        self.assertLessEqual(mid - NOW, 86400 + 3600)


class DayStartReading(unittest.TestCase):
    def test_claude_day_start_must_be_from_today(self):
        with tempfile.TemporaryDirectory() as t:
            p = t + "/d.json"
            json.dump({"seven_day": {"used_percentage": 21, "resets_at": 7}, "_written_at": NOW}, open(p, "w"))
            self.assertEqual(ug.claude_day_start(NOW - 100, p)["pct"], 21.0)
            self.assertIsNone(ug.claude_day_start(NOW + 100, p))


class ClaudeWeekly1275(OrcaAccounts):
    """Issue 1275: Claude headroom is percent left of the weekly limit over the time to the reset,
    summed over every managed account, with no fixed daily cap."""
    ST = {"v": ug.STATE_VERSION, "date": "d1", "baseline": 40, "resets_at": FUT}

    def test_no_daily_cap_blocks_or_nags_claude(self):
        verdict, detail, _ = ug.decide(D(52), self.ST, "d1", NOW, 12, 95, auto=True, daily_cap=False)
        self.assertEqual(verdict, "allowed")
        self.assertNotIn("cap", detail)
        self.assertNotIn("note", detail)

    def test_the_daily_cap_still_applies_to_other_providers(self):
        self.assertEqual(ug.decide(D(52), self.ST, "d1", NOW, 12, 95, auto=True)[0], "blocked")

    def test_automatic_claude_start_past_the_old_cap_is_allowed_while_weekly_room_remains(self):
        self.gate(orca_accounts(60))
        with open(ug.STATE + "/claude.json", "w") as f:
            json.dump({**self.ST, "date": ug.datetime.fromtimestamp(NOW).strftime("%Y-%m-%d")}, f)
        result = ug.run("claude", 5, 95, now=NOW, auto=True)
        self.assertEqual(result["verdict"], "allowed")
        self.assertNotEqual(result.get("reason"), "daily cap")

    def test_combined_headroom_sums_every_account(self):
        self.gate(orca_accounts(60, [("bbbbbbbb-2", 40), ("cccccccc-3", 95)]))
        result = ug.run("claude", None, 95, now=NOW)
        self.assertEqual((result["accounts"], result["headroom"]), (3, 90.0))  # 35 + 55 + 0
        self.assertEqual(result["pace"], 90.0)  # a day to the reset

    def test_combined_headroom_holds_back_the_reserve(self):
        self.gate(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        ug.live_workers = mock.Mock(return_value=rows(2))
        self.addCleanup(setattr, ug, "live_workers", lambda provider: [])
        result = ug.run("claude", None, 95, now=NOW)
        self.assertEqual(result["headroom"], 88.0)  # 90 minus two workers at 1 point

    def test_active_account_near_the_ceiling_blocks_without_switching(self):
        calls = self.gate(orca_accounts(94, [("bbbbbbbb-2", 10)]))
        with mock.patch.object(ug, "live_workers", return_value=rows(2)):
            result = ug.run("claude", None, 95, now=NOW)
        self.assertFalse([c for c in calls if c[1:3] == ["account", "select"]])
        self.assertEqual(result["verdict"], "blocked")

    def test_every_account_full_blocks_with_no_headroom(self):
        self.gate(orca_accounts(96, [("bbbbbbbb-2", 97)]))
        result = ug.run("claude", None, 95, now=NOW)
        self.assertEqual((result["verdict"], result["headroom"]), ("blocked", 0.0))

    def regate(self, listing):
        """A later call with a new listing but the same state directory."""
        state = ug.STATE
        self.gate(listing)
        keep = mock.patch.object(ug, "STATE", state)
        keep.start()
        self.addCleanup(keep.stop)

    def test_a_failed_account_reading_keeps_its_last_good_one(self):
        self.gate(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        self.assertEqual(ug.claude_combined(95, 0.0, NOW)["headroom"], 90.0)
        failed = json.loads(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        failed["result"]["rateLimits"]["inactiveClaudeAccounts"][0]["rateLimits"] = {}
        self.regate(json.dumps(failed))
        self.assertEqual(ug.claude_combined(95, 0.0, NOW)["headroom"], 90.0)  # not 35, not blocked

    def test_a_failed_active_reading_keeps_its_last_good_one(self):
        self.gate(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        ug.claude_combined(95, 0.0, NOW)
        failed = json.loads(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        failed["result"]["rateLimits"]["claude"] = {"updatedAt": int(NOW * 1000)}
        self.regate(json.dumps(failed))
        self.assertEqual(ug.claude_reading()["pct"], 60)

    def test_a_failed_reading_with_nothing_saved_is_not_counted_as_zero(self):
        failed = json.loads(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        failed["result"]["rateLimits"]["inactiveClaudeAccounts"][0]["rateLimits"] = {}
        self.gate(json.dumps(failed))
        self.assertEqual(ug.claude_combined(95, 0.0, NOW), {"accounts": 1, "headroom": 35.0, "pace": 35.0, "unread": ["bbbbbbbb-2"]})

    def test_an_old_last_good_reading_is_dropped(self):
        self.gate(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        ug.claude_combined(95, 0.0, NOW)
        failed = json.loads(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        failed["result"]["rateLimits"]["inactiveClaudeAccounts"][0]["rateLimits"] = {}
        self.regate(json.dumps(failed))
        with mock.patch.object(ug.time, "time", return_value=NOW + 3 * 3600):
            self.assertEqual(ug.claude_combined(95, 0.0, NOW)["accounts"], 1)

    def test_show_prints_the_combined_claude_headroom(self):
        self.gate(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(ug.main(["show", "--provider", "claude"]), 0)
        self.assertIn("claude combined headroom: 98 points across 2 accounts", out.getvalue())

    def rate_limited(self, retry_at):
        """A listing whose inactive account failed: status error, no weekly, a retryAtMs."""
        listing = json.loads(orca_accounts(60, [("bbbbbbbb-2", 40)]))
        listing["result"]["rateLimits"]["inactiveClaudeAccounts"][0]["rateLimits"] = {
            "weekly": None, "status": "error",
            "usageMetadata": {"failureKind": "rate-limited", "retryAtMs": int(retry_at * 1000)}}
        return json.dumps(listing)

    def count_lists(self, calls):
        return sum(1 for c in calls if c[1:3] == ["account", "list"])

    def test_a_failed_inactive_account_is_read_again_after_retry_at(self):
        calls = self.gate(self.rate_limited(NOW - 60))
        replies = [self.rate_limited(NOW - 60), orca_accounts(60, [("bbbbbbbb-2", 40)])]

        def listing(args, **kwargs):
            calls.append(args)
            return mock.Mock(returncode=0, stdout=replies.pop(0))
        with mock.patch.object(ug.subprocess, "run", listing):
            combined = ug.claude_combined(95, 0.0, NOW)
        self.assertEqual((combined["accounts"], combined["headroom"], combined["unread"]), (2, 90.0, []))
        self.assertEqual(self.count_lists(calls), 2)
        saved = json.load(open(ug.STATE + "/claude-accounts.last-good.json"))
        self.assertEqual(saved["bbbbbbbb-2"]["pct"], 40)  # kept as that account's last good reading

    def test_a_failed_inactive_account_is_not_read_again_before_retry_at(self):
        calls = self.gate(self.rate_limited(NOW + 600))
        combined = ug.claude_combined(95, 0.0, NOW)
        self.assertEqual(self.count_lists(calls), 1)
        self.assertEqual((combined["accounts"], combined["unread"]), (1, ["bbbbbbbb-2"]))

    def test_show_names_an_account_with_no_reading_yet(self):
        self.gate(self.rate_limited(NOW + 600))
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(ug.main(["show", "--provider", "claude"]), 0)
        self.assertIn("across 1 accounts", out.getvalue())
        self.assertIn("claude account bbbbbbbb: not read yet", out.getvalue())


class Show(unittest.TestCase):
    def test_show_lists_every_provider_in_one_table(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: {"pct": 31.0, "resets_at": FUT, "observed_at": NOW}}), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(ug.main(["show"]), 0)
        text = out.getvalue()
        for name in ("claude", "grok", "antigravity/claude", "antigravity/gemini-flash", "antigravity/gemini-pro", "no fresh"):
            self.assertIn(name, text)
        self.assertNotIn("cursor included", text)
        self.assertEqual(len([l for l in text.splitlines() if l.startswith("claude")]), 1)

    def test_show_grok_prints_a_line_without_json(self):
        for live in (0, 2):
            with mock.patch.object(ug, "live_workers", return_value=rows(live)), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
            line = [l for l in out.getvalue().splitlines() if l.startswith("grok")]
            self.assertEqual(len(line), 1)
            self.assertIn("allowed" if live == 0 else "blocked", line[0])

    def test_show_grok_weekly_and_402_blocked_display_reason_reset_and_running(self):
        for text, expected_tag in (("You hit your weekly limit.", "weekly"),
                                   ("402 usage balance exhausted", "402")):
            with self.subTest(expected_tag=expected_tag), tempfile.TemporaryDirectory() as t:
                block_file = os.path.join(t, "grok-exhausted.json")
                until = ug.record_grok_exhausted(text, now=NOW, path=block_file)
                with mock.patch.object(ug, "GROK_BLOCK_FILE", block_file), \
                        mock.patch.object(ug, "live_workers", return_value=rows(1)), \
                        mock.patch.object(ug.time, "time", return_value=NOW), \
                        contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
                line = [l for l in out.getvalue().splitlines() if l.startswith("grok ")][0]
                self.assertIn("blocked", line)
                self.assertIn(expected_tag, line)
                self.assertIn(block_file, line)
                self.assertIn(" 1 ", line)
                self.assertGreaterEqual(line.count(ug.local(until)), 2)
                with mock.patch.object(ug, "GROK_BLOCK_FILE", block_file), \
                        mock.patch.object(ug, "live_workers", return_value=rows(1)), \
                        mock.patch.object(ug.time, "time", return_value=NOW), \
                        contextlib.redirect_stdout(io.StringIO()) as out_json:
                    self.assertEqual(ug.main(["show", "--provider", "grok", "--json"]), 0)
                row = json.loads(out_json.getvalue())
                self.assertEqual((row["verdict"], row["running"], row["resets_local"]), ("blocked", 1, ug.local(until)))

    def test_show_grok_hosts_notes_and_matching_host(self):
        cases = [
            ([], "grok_hosts is empty"),
            (["host-b"], "host-a not in grok_hosts"),
            (["HOST-A"], None),
        ]
        for hosts, expected in cases:
            with self.subTest(hosts=hosts), tempfile.TemporaryDirectory() as t:
                cfg = os.path.join(t, "fleet-pull.json")
                with open(cfg, "w") as handle:
                    json.dump({"grok_hosts": hosts}, handle)
                with mock.patch.dict(os.environ, {"FLEET_PULL_CONFIG": cfg}), \
                        mock.patch.object(ug, "this_host", return_value="host-a"), \
                        mock.patch.object(ug, "live_workers", return_value=rows(1)), \
                        contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
                line = [l for l in out.getvalue().splitlines() if l.startswith("grok ")][0]
                self.assertIn("allowed", line)
                self.assertIn(" 1 ", line)
                self.assertIn("Orca worker state", line)
                if expected:
                    self.assertIn(expected, line)
                    self.assertIn(expected, out.getvalue().splitlines()[-1])
                else:
                    self.assertNotIn("not in grok_hosts", line)
                    self.assertNotIn("grok_hosts is empty", line)

    def test_show_grok_missing_or_malformed_block_file_degrades_safely(self):
        bad_payloads = ["", "{bad", "[]", "{}", '{"until": true}', '{"until": "nan"}']
        with tempfile.TemporaryDirectory() as t:
            missing = os.path.join(t, "missing.json")
            with mock.patch.object(ug, "GROK_BLOCK_FILE", missing), \
                    mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
            self.assertIn("allowed", [l for l in out.getvalue().splitlines() if l.startswith("grok ")][0])
            for idx, payload in enumerate(bad_payloads):
                with self.subTest(payload=payload):
                    bad = os.path.join(t, f"bad-{idx}.json")
                    with open(bad, "w") as handle:
                        handle.write(payload)
                    with mock.patch.object(ug, "GROK_BLOCK_FILE", bad), \
                            mock.patch.object(ug, "live_workers", return_value=rows(1)), \
                            contextlib.redirect_stdout(io.StringIO()) as out:
                        self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
                    line = [l for l in out.getvalue().splitlines() if l.startswith("grok ")][0]
                    self.assertIn("unknown", line)
                    self.assertIn("grok-exhausted.json", line)
                    self.assertIn(" 1 ", line)
            with mock.patch.object(ug, "GROK_BLOCK_FILE", t), \
                    mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
            self.assertIn("unknown", [l for l in out.getvalue().splitlines() if l.startswith("grok ")][0])

    def test_show_grok_missing_or_malformed_fleet_pull_config_degrades_safely(self):
        with tempfile.TemporaryDirectory() as t:
            missing = os.path.join(t, "missing-pull.json")
            with mock.patch.dict(os.environ, {"FLEET_PULL_CONFIG": missing}), \
                    mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
            self.assertNotIn("fleet pull config", out.getvalue())
            for idx, (payload, expected) in enumerate((
                ("", "fleet pull config unreadable or malformed"),
                ("{bad", "fleet pull config unreadable or malformed"),
                ("[]", "fleet pull config unreadable or malformed"),
                ('{"grok_hosts": "host-a"}', "fleet pull config grok_hosts is not a list"),
            )):
                with self.subTest(payload=payload):
                    cfg = os.path.join(t, f"pull-{idx}.json")
                    with open(cfg, "w") as handle:
                        handle.write(payload)
                    with mock.patch.dict(os.environ, {"FLEET_PULL_CONFIG": cfg}), \
                            mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                            contextlib.redirect_stdout(io.StringIO()) as out:
                        self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
                    self.assertIn(expected, out.getvalue())
            with mock.patch.dict(os.environ, {"FLEET_PULL_CONFIG": t}), \
                    mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(ug.main(["show", "--provider", "grok"]), 0)
            self.assertIn("fleet pull config unreadable or malformed", out.getvalue())

    def test_show_provider_cursor_still_works(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"cursor": lambda: None}), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(ug.main(["show", "--provider", "cursor"]), 0)
        self.assertIn("cursor included", out.getvalue())

    def test_show_json_is_a_list(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: None}), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            ug.main(["show", "--json"])
        self.assertEqual(sorted(r["provider"] for r in json.loads(out.getvalue())), ["antigravity/claude", "antigravity/gemini-flash", "antigravity/gemini-pro", "claude", "grok"])


def summary(pct, ends=FUT, began=NOW - 29 * 86400, enabled=True):
    return {"billingCycleStart": ug.datetime.fromtimestamp(began, timezone.utc).isoformat(),
            "billingCycleEnd": ug.datetime.fromtimestamp(ends, timezone.utc).isoformat(),
            "individualUsage": {"plan": {"enabled": enabled, "totalPercentUsed": pct}}}


class Cursor(unittest.TestCase):
    """Only the Auto + Composer pool establishes Composer headroom."""

    def test_auto_composer_pool_controls_verdict_and_show(self):
        for pct, expected in [(0, 0), (42.5, 0), (95, 0), (100, 3)]:  # Cursor included ceiling is 100
            with self.subTest(pct=pct), tempfile.TemporaryDirectory() as t, \
                    mock.patch.object(ug, "STATE", t), \
                    mock.patch.object(ug.time, "time", return_value=NOW), \
                    mock.patch.object(ug, "live_workers", return_value=rows(0)):
                payload = summary(100 if pct < 95 else 0)
                payload["individualUsage"]["plan"].update(autoPercentUsed=pct, apiPercentUsed=100)
                reading = ug.cursor_parse(payload, NOW)
                self.assertEqual(reading, {"pct": pct, "resets_at": FUT, "observed_at": NOW})
                with mock.patch.dict(ug.READERS, {"cursor": lambda: reading}), \
                        contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(ug.main(["check", "--provider", "cursor"]), expected)
                    row = json.loads(out.getvalue())
                    self.assertEqual(row["weekly_used"], pct)
                    self.assertEqual(row["resets_at"], FUT)
                    self.assertIn("cursor included", ug.table([row]))

    def check(self, pct, baseline=None, ends=NOW + 10 * 86400, running=0, cap=None):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=rows(running)):
            if pct is not None:
                path = t + "/summary.json"
                json.dump(summary(pct, ends), open(path, "w"))
                os.environ["USAGE_GATE_CURSOR_SUMMARY"] = path
                ug.CURSOR_SUMMARY = path
            else:
                ug.CURSOR_SUMMARY = NO_CURSOR
            if baseline is not None:
                json.dump({"v": ug.STATE_VERSION, "date": ug.datetime.fromtimestamp(NOW).strftime("%Y-%m-%d"), "baseline": baseline,
                           "resets_at": ends}, open(t + "/cursor.json", "w"))
            try:
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    status = ug.main(["check", "--provider", "cursor", *(["--cap", str(cap)] if cap else [])])
            finally:
                ug.CURSOR_SUMMARY = NO_CURSOR
                os.environ.pop("USAGE_GATE_CURSOR_SUMMARY", None)
            return status, json.loads(out.getvalue())

    def test_grok_reviewer_uses_the_shared_cursor_pool(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)):
            path = t + "/summary.json"
            payload = summary(100)
            payload["individualUsage"]["plan"].update(autoPercentUsed=10)
            json.dump(payload, open(path, "w"))
            os.environ["USAGE_GATE_CURSOR_SUMMARY"] = path
            ug.CURSOR_SUMMARY = path
            try:
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(ug.main(["check", "--provider", "cursor", "--model", "grok-4.7-high"]), 0)
                self.assertEqual(json.loads(out.getvalue())["weekly_used"], 10)
            finally:
                os.environ.pop("USAGE_GATE_CURSOR_SUMMARY", None)
                ug.CURSOR_SUMMARY = None

    def test_grok_is_its_own_family(self):
        self.assertEqual(ug.family({"provider": "cursor", "model": "grok-4.7-high"}), "grok")

    def test_recorded_period_usage_counts_a_non_composer_model(self):
        """GetCurrentPeriodUsage lists grok-4.7-high in autoBucketModels.

        usage-summary's autoPercentUsed was 0 at the same time. The reading uses the
        period percent that covers the listed model, never that zero.
        """
        # Recorded GetCurrentPeriodUsage body. autoBucketModels includes grok-4.7-high.
        payload = json.loads(r'''{
          "billingCycleStart": "1793972416493",
          "billingCycleEnd": "1794577216493",
          "planUsage": {"autoPercentUsed": 47.0016708954762, "totalPercentUsed": 47.0016708954762},
          "autoBucketModels": ["default", "composer-1.5", "composer-2", "composer-2-fast", "composer-2.5",
            "composer-2.5-fast", "vega", "vega-medium", "vega-high", "vega-xhigh", "vega-fast-medium",
            "vega-fast-high", "vega-fast-xhigh", "grok-4.5", "cursor-grok-4.5", "cursor-grok-4.5-low",
            "cursor-grok-4.5-low-fast", "cursor-grok-4.5-medium", "cursor-grok-4.5-medium-fast",
            "cursor-grok-4.5-high", "cursor-grok-4.5-high-fast", "grok-4.5-medium", "grok-4.5-fast-medium",
            "grok-4.5-high", "grok-4.5-fast-high", "grok-4.5-xhigh", "grok-4.5-fast-xhigh", "grok-4.6",
            "cursor-grok-4.6", "cursor-grok-4.6-low", "cursor-grok-4.6-low-fast", "cursor-grok-4.6-medium",
            "cursor-grok-4.6-medium-fast", "cursor-grok-4.6-high", "cursor-grok-4.6-high-fast",
            "cursor-grok-4.6-xhigh", "cursor-grok-4.6-xhigh-fast", "grok-4.7", "grok-4.7-fast", "grok-4.7-low",
            "grok-4.7-low-fast", "grok-4.7-medium", "grok-4.7-medium-fast", "grok-4.7-high",
            "grok-4.7-high-fast", "composer-1"]
        }''')
        self.assertIn("grok-4.7-high", payload["autoBucketModels"])
        self.assertFalse(any(model.startswith("composer") for model in ("grok-4.7-high",)))
        payload["individualUsage"] = {"plan": {
            "enabled": True, "autoPercentUsed": 0, "apiPercentUsed": 0, "totalPercentUsed": 0}}
        reading = ug.cursor_parse(payload, NOW)
        counted = payload["planUsage"]["autoPercentUsed"]
        self.assertEqual(reading["pct"], counted)
        self.assertIn("grok-4.7-high", reading["models"])
        self.assertEqual(reading["resets_at"], float(payload["billingCycleEnd"]) / 1000)
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)):
            path = t + "/summary.json"
            json.dump(payload, open(path, "w"))
            os.environ["USAGE_GATE_CURSOR_SUMMARY"] = path
            ug.CURSOR_SUMMARY = path
            try:
                for model in ("grok-4.7-high", "grok-4.7-high-fast"):
                    with contextlib.redirect_stdout(io.StringIO()) as out:
                        self.assertEqual(ug.main(["check", "--provider", "cursor", "--model", model]), 0)
                    self.assertEqual(json.loads(out.getvalue())["weekly_used"], counted)
            finally:
                ug.CURSOR_SUMMARY = NO_CURSOR
                os.environ.pop("USAGE_GATE_CURSOR_SUMMARY", None)

    def test_cursor_models_are_high_and_high_fast_only(self):
        self.assertEqual(ug.CURSOR_MODELS, ("grok-4.7-high", "grok-4.7-high-fast", "grok-4.7-high"))
        self.assertNotIn("grok-4.7-xhigh", ug.CURSOR_MODELS)
        self.assertEqual(ug.family({"provider": "cursor", "model": "grok-4.7-high-fast"}), "grok")

    def test_worker_model_absent_from_the_measured_bucket_is_refused(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)):
            payload = summary(10)
            payload["individualUsage"]["plan"].update(autoPercentUsed=10, apiPercentUsed=0)
            payload["planUsage"] = {"autoPercentUsed": 10, "totalPercentUsed": 10}
            payload["autoBucketModels"] = ["composer-2.5", "composer-2.5-fast"]
            path = t + "/summary.json"
            json.dump(payload, open(path, "w"))
            os.environ["USAGE_GATE_CURSOR_SUMMARY"] = path
            ug.CURSOR_SUMMARY = path
            try:
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    status = ug.main(["check", "--provider", "cursor", "--model", "grok-4.7-high"])
                    row = json.loads(out.getvalue())
                self.assertNotEqual((status, row["verdict"]), (0, "allowed"))
                self.assertNotIn("weekly_used", row)
                self.assertIn("does not measure", row["reason"])
            finally:
                ug.CURSOR_SUMMARY = NO_CURSOR
                os.environ.pop("USAGE_GATE_CURSOR_SUMMARY", None)

    def test_non_composer_model_never_allowed_from_auto_composer_pool(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)):
            path = t + "/summary.json"
            payload = summary(100)
            payload["individualUsage"]["plan"].update(autoPercentUsed=10, apiPercentUsed=100)
            json.dump(payload, open(path, "w"))
            os.environ["USAGE_GATE_CURSOR_SUMMARY"] = path
            ug.CURSOR_SUMMARY = path
            try:
                for args in (["check", "--provider", "cursor"],
                             ["check", "--provider", "cursor", "--model", "grok-4.7-high"]):
                    with contextlib.redirect_stdout(io.StringIO()) as out:
                        self.assertEqual(ug.main(args), 0)
                        row = json.loads(out.getvalue())
                        self.assertEqual(row["verdict"], "allowed")
                        self.assertEqual(row["weekly_used"], 10)
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    status = ug.main(["check", "--provider", "cursor", "--model", "gpt-5.6-sol-high"])
                    row = json.loads(out.getvalue())
                self.assertNotEqual((status, row["verdict"]), (0, "allowed"))
                self.assertNotIn("weekly_used", row)
                self.assertIn("read the Cursor dashboard", row["reason"])
            finally:
                ug.CURSOR_SUMMARY = NO_CURSOR
                os.environ.pop("USAGE_GATE_CURSOR_SUMMARY", None)

    def test_composer_allowance_cannot_be_inferred_from_aggregate_plan_usage(self):
        status, row = self.check(100, baseline=100)
        self.assertEqual((status, row["verdict"]), (4, "unknown"))
        self.assertIn("included-usage", row["reason"])
        self.assertNotIn("weekly_used", row)

    def test_aggregate_plan_usage_never_supplies_composer_usage(self):
        for pct, baseline, running in [(0, 0, 0), (53, 48, 0), (100, 100, 3)]:
            with self.subTest(pct=pct):
                status, row = self.check(pct, baseline=baseline, running=running)
                self.assertEqual((status, row["verdict"]), (4, "unknown"))
                self.assertNotIn("weekly_used", row)
                self.assertIn("read the Cursor dashboard", row["reason"])

    def test_missing_plan_and_source_have_no_composer_reading(self):
        self.assertIsNone(ug.cursor_parse({}, NOW))
        self.assertIsNone(ug.cursor_parse(summary(10, enabled=False), NOW))
        self.assertEqual(self.check(None)[0], 4)

    def test_desktop_and_cli_credentials_read_the_same_pool_without_disclosure(self):
        import base64, sqlite3, urllib.parse, urllib.request
        token = "synthetic." + base64.urlsafe_b64encode(
            b'{"sub":"auth|synthetic-user"}').decode().rstrip("=") + ".signature"
        cases = [("darwin", "desktop"), ("linux", "desktop"),
                 ("darwin", "keychain"), ("darwin", "file"),
                 ("linux", "file"), ("linux", "xdg"),
                 ("darwin", "opaque-desktop-cli"), ("linux", "broken-desktop-cli"),
                 ("darwin", "none"), ("linux", "none")]
        for platform, source in cases:
            with self.subTest(platform=platform, source=source), tempfile.TemporaryDirectory() as t, \
                    mock.patch.object(ug, "HOME", t), mock.patch.object(ug, "CURSOR_SUMMARY", None), \
                    mock.patch.object(ug.sys, "platform", platform), \
                    mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": t + "/config-override"} if source == "xdg" else {}, clear=True), \
                    mock.patch.object(ug.time, "time", return_value=NOW), \
                    mock.patch.object(ug.subprocess, "run", return_value=mock.Mock(
                        returncode=0 if source == "keychain" else 44,
                        stdout=token if source == "keychain" else "", stderr="")) as command, \
                    mock.patch.object(urllib.request, "urlopen") as fetch, \
                    contextlib.redirect_stdout(io.StringIO()) as output, \
                    contextlib.redirect_stderr(io.StringIO()) as errors:
                if source in ("desktop", "opaque-desktop-cli", "broken-desktop-cli"):
                    db = t + ("/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
                              if platform == "darwin" else "/.config/Cursor/User/globalStorage/state.vscdb")
                    os.makedirs(os.path.dirname(db))
                    if source == "broken-desktop-cli":
                        with open(db, "w") as f:
                            f.write("invalid database")
                    else:
                        with sqlite3.connect(db) as con:
                            con.execute("create table ItemTable (key text, value text)")
                            con.execute("insert into ItemTable values (?, ?)",
                                        ("cursorAuth/accessToken", "opaque" if source == "opaque-desktop-cli" else token))
                if source in ("file", "xdg", "opaque-desktop-cli", "broken-desktop-cli"):
                    auth = (t + "/.cursor/auth.json" if platform == "darwin" else
                            t + ("/config-override" if source == "xdg" else "/.config") + "/cursor/auth.json")
                    os.makedirs(os.path.dirname(auth), exist_ok=True)
                    with open(auth, "w") as f:
                        json.dump({"accessToken": token}, f)
                payload = summary(100)
                payload["individualUsage"]["plan"]["autoPercentUsed"] = 23.5
                fetch.return_value.__enter__.return_value = io.StringIO(json.dumps(payload))
                reading = ug.cursor_reading()
                if source == "none":
                    self.assertIsNone(reading)
                    fetch.assert_not_called()
                else:
                    self.assertEqual(reading["pct"], 23.5)
                    self.assertEqual(reading["resets_at"], FUT)
                    request = fetch.call_args.args[0]
                    self.assertEqual(request.full_url, ug.CURSOR_PERIOD_URL)
                    self.assertEqual(request.get_header("Authorization"), "Bearer " + token)
                    self.assertEqual(request.data, b"{}")
                    self.assertIsNone(request.get_header("Cookie"))
                if source == "keychain":
                    self.assertEqual(command.call_args.args[0], ["security", "find-generic-password",
                                     "-a", "cursor-user", "-s", "cursor-access-token", "-w"])
                self.assertNotIn(token, output.getvalue() + errors.getvalue())
                for call in command.call_args_list:
                    self.assertNotIn(token, str(call))

    def test_rejected_desktop_token_falls_through_to_cli_store(self):
        import base64, sqlite3, urllib.error, urllib.request
        def jwt(user):
            return "synthetic." + base64.urlsafe_b64encode(
                ('{"sub":"auth|%s"}' % user).encode()).decode().rstrip("=") + ".signature"
        stale, live = jwt("stale-user"), jwt("live-user")
        payload = summary(100)
        payload["individualUsage"]["plan"]["autoPercentUsed"] = 7.5
        def respond(request, timeout):
            if request.get_header("Authorization") == "Bearer " + stale:
                raise urllib.error.HTTPError(request.full_url, 401, "Unauthorized", {}, None)
            body = mock.MagicMock()
            body.__enter__.return_value = io.StringIO(json.dumps(payload))
            return body
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "HOME", t), \
                mock.patch.object(ug, "CURSOR_SUMMARY", None), mock.patch.object(ug.sys, "platform", "linux"), \
                mock.patch.dict(os.environ, {}, clear=True), mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(urllib.request, "urlopen", side_effect=respond) as fetch:
            db = t + "/.config/Cursor/User/globalStorage/state.vscdb"
            os.makedirs(os.path.dirname(db))
            with sqlite3.connect(db) as con:
                con.execute("create table ItemTable (key text, value text)")
                con.execute("insert into ItemTable values (?, ?)", ("cursorAuth/accessToken", stale))
            os.makedirs(t + "/.config/cursor", exist_ok=True)
            with open(t + "/.config/cursor/auth.json", "w") as f:
                json.dump({"accessToken": live}, f)
            reading = ug.cursor_reading()
            self.assertEqual(reading["pct"], 7.5)
            self.assertEqual(reading["resets_at"], FUT)
            self.assertEqual(reading["source"], ug.CURSOR_PERIOD_URL)
            self.assertEqual(fetch.call_count, 2)
            self.assertTrue(all(call.args[0].full_url == ug.CURSOR_PERIOD_URL for call in fetch.call_args_list))


class AutoCap(unittest.TestCase):
    """Default cap: what is left of the week under the ceiling, spread over the days left."""

    def mid(self):
        return ug.local_midnight(NOW)

    def test_cap_is_remaining_week_over_days_left(self):
        resets = self.mid() + 4 * 86400                      # today plus 3 more days
        self.assertEqual(ug.auto_cap(35.0, resets, NOW, 95), 15.0)   # (95 - 35) / 4

    def test_a_partial_last_day_counts_as_a_fraction(self):
        resets = self.mid() + 3.125 * 86400                  # resets 03:00 on the 4th day
        self.assertEqual(ug.auto_cap(42.0, resets, NOW, 95), 17.0)   # 53 / 3.125

    def test_the_last_day_may_use_everything_left(self):
        resets = self.mid() + 0.5 * 86400
        self.assertEqual(ug.auto_cap(80.0, resets, NOW, 95), 15.0)

    def test_nothing_left_is_a_zero_cap(self):
        self.assertEqual(ug.auto_cap(97.0, self.mid() + 3 * 86400, NOW, 95), 0.0)

    def test_unknown_reset_falls_back_to_a_seventh_of_the_ceiling(self):
        self.assertEqual(ug.auto_cap(10.0, None, NOW, 95), round(95 / 7, 1))

    def test_decide_uses_the_auto_cap_when_cap_is_none(self):
        resets = self.mid() + 4 * 86400
        v, d, _ = ug.decide(D(50, resets), None, "d1", NOW, None, 95, 0.0, D(35, resets))
        self.assertEqual((v, d["cap"], d["today_used"]), ("allowed", 15.0, 15.0))   # spent 15 of 15
        v, d, _ = ug.decide(D(45, resets), None, "d1", NOW, None, 95, 0.0, D(35, resets))
        self.assertEqual((v, d["cap"], d["today_used"]), ("allowed", 15.0, 10.0))

    def test_cli_default_is_the_auto_cap_and_a_number_still_fixes_it(self):
        resets = self.mid() + 4 * 86400
        reading = {"pct": 45.0, "resets_at": resets, "observed_at": NOW}
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"cursor": lambda: reading}), \
                mock.patch.object(ug, "live_workers", lambda p: []), \
                mock.patch.object(ug, "start_of_day", lambda r, p, m: {"pct": 35.0, "resets_at": resets}), \
                mock.patch.object(ug.time, "time", lambda: NOW):
            self.assertEqual(ug.run("cursor", None, 95)["cap"], 15.0)
            os.remove(t + "/cursor.json")
            self.assertEqual(ug.run("cursor", 12, 95)["cap"], 12)


class IdleReading(unittest.TestCase):
    def test_idle_reading_still_blocks_with_running_reserve_and_expired_week_stays_unknown(self):
        old = ug.local_midnight(NOW) - 10
        reading = {"pct": 94.0, "resets_at": FUT, "observed_at": old}
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: reading}), \
                mock.patch.object(ug, "live_workers", return_value=rows(1)):
            self.assertEqual(ug.run("claude", 12, 95, now=NOW)["verdict"], "unknown")
            reading["resets_at"] = NOW - 1
            self.assertEqual(ug.run("claude", 12, 95, now=NOW)["verdict"], "unknown")



GROK_BUSY = {"provider": "grok", "verdict": "blocked", "reason": "2 live grok workers per host"}


class GrokOnHost2136(unittest.TestCase):
    """check --provider grok --host B counts B's own worker list, not this host's (#2136)."""

    def setUp(self):
        ug.ACTIVE_WORKERS.clear()
        ug.REMOTE_WORKERS.clear()
        self.addCleanup(ug.ACTIVE_WORKERS.clear)
        self.addCleanup(ug.REMOTE_WORKERS.clear)
        live = {"agent": "grok", "liveness": "live"}
        self.lists = {None: [live, live], "B": [], "blueDevil": []}

    def serve(self):
        calls = []

        def out(args, **kwargs):
            calls.append(args)
            host = args[args.index("--on") + 1] if "--on" in args else None
            if self.lists[host] is None:
                raise RuntimeError("unreachable")
            return mock.Mock(stdout=json.dumps({"result": {"workers": self.lists[host], "scope": {"source": "all"}}}))
        return calls, mock.patch.object(ug.subprocess, "run", side_effect=out)

    def gate(self, *extra):
        with mock.patch.object(ug, "live_workers", real_live_workers), \
                mock.patch.object(ug, "grok_blocked_until", return_value=None), \
                mock.patch.object(ug, "this_host", return_value="a"), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            status = ug.main(["check", "--provider", "grok", *extra])
        return status, json.loads(out.getvalue())

    def test_a_local_grok_worker_does_not_block_another_host(self):
        calls, patched = self.serve()
        with patched:
            status, result = self.gate("--host", "B")
        self.assertEqual((status, result["verdict"]), (0, "allowed"))
        self.assertEqual(result["source"], "Orca worker state: live grok workers on B")
        self.assertTrue(all("--on" in c and c[c.index("--on") + 1] == "B" for c in calls))

    def test_a_grok_worker_on_that_host_blocks(self):
        self.lists["B"] = [{"agent": "grok", "liveness": "live"}] * 2
        self.lists[None] = []
        calls, patched = self.serve()
        with patched:
            status, result = self.gate("--host", "B")
        self.assertEqual((status, result["verdict"], result["running"]), (3, "blocked", 2))

    def test_no_host_or_this_host_counts_this_hosts_rows(self):
        for extra in ((), ("--host", "A"), ("--host", "local")):
            ug.ACTIVE_WORKERS.clear()
            calls, patched = self.serve()
            with patched:
                status, result = self.gate(*extra)
            self.assertEqual((status, result["verdict"], result["source"]),
                             (3, "blocked", "Orca worker state: live grok workers on this host"))
            self.assertFalse(any("--on" in c for c in calls))

    def test_an_unreadable_host_list_is_unknown(self):
        self.lists["B"] = None
        calls, patched = self.serve()
        with patched:
            status, result = self.gate("--host", "B")
        self.assertEqual((status, result["verdict"]), (4, "unknown"))

    def test_the_hosts_case_reaches_worker_list_unchanged(self):
        calls, patched = self.serve()
        with patched:
            status, result = self.gate("--host", "blueDevil")
        self.assertEqual((status, result["verdict"]), (0, "allowed"))
        self.assertEqual([c[c.index("--on") + 1] for c in calls], ["blueDevil"])
        with mock.patch.object(ug, "this_host", return_value="a"):
            self.assertIsNone(ug.remote_host("A"))  # matching this host stays case insensitive

    def test_pick_uses_the_named_hosts_claude_count_and_omits_grok(self):
        seen = []
        with mock.patch.object(ug, "run", side_effect=lambda provider, *a, **k: seen.append((provider, k.get("host")))
                               or {"provider": provider, "verdict": "blocked"}), \
                mock.patch.object(ug, "load_presets", return_value={"roles": {"qa-sdet": {
                    "chain": [{"provider": "claude", "model": "opus", "effort": "high"},
                              {"provider": "grok", "model": "grok-4.7"}]}}}), \
                mock.patch.object(ug, "grok_verifier_row", side_effect=lambda row, hosts: row):
            result = ug.pick("qa-sdet", None, None, 95, 1, hosts=("B",))
        self.assertIn(("claude", "B"), seen)
        self.assertNotIn("grok", [p for p, _ in seen])
        self.assertEqual((result["selected"], result["queue"]), (None, True))


class Pick(unittest.TestCase):
    def setUp(self):
        patcher = mock.patch.object(ug, "grok_result", return_value=GROK_BUSY)
        patcher.start()
        self.addCleanup(patcher.stop)
        pinned = claude_ceiling_95()  # fixtures below sit around 95
        pinned.start()
        self.addCleanup(pinned.stop)

    def invoke(self, chain=None, role="dev", claude=44, other=41, extra=(), pin=False,
               running=0, default=False, cap=12, other_baseline=40):
        readings = {}   # "other" stands in for a second gated provider with a readable weekly percent
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"other": lambda: readings.get("other")}), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=rows(running)), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()) as err:
            chain = chain or [{"provider": "claude", "model": "sonnet", "effort": "medium"},
                              {"provider": "other", "model": "gpt-test", "effort": "low"},
                              {"provider": "ungated", "model": "claude-test"},
                              {"provider": "antigravity", "model": "gemini-test"}]
            presets = {"default_chain": ["other", "claude", "ungated", "antigravity"],
                       "roles": {"fullstack-dev" if default else role:
                                 {"chain": chain, "tier": "workhorse", "pin": pin}}}
            with open(t + "/presets.json", "w") as f:
                json.dump(presets, f)
            for provider, pct in (("claude", claude), ("other", other)):
                if pct is None:
                    continue
                with open(t + "/" + provider + ".json", "w") as f:
                    json.dump({"v": ug.STATE_VERSION, "date": ug.datetime.fromtimestamp(NOW).strftime("%Y-%m-%d"),
                               "baseline": other_baseline if provider == "other" else 40, "resets_at": FUT}, f)
                if provider == "claude":
                    with open(t + "/claude-rate-limits.json", "w") as f:
                        json.dump({"seven_day": {"used_percentage": pct, "resets_at": FUT},
                                   "_written_at": NOW}, f)
                else:
                    readings["other"] = {"pct": pct, "resets_at": FUT, "observed_at": NOW}
            with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": t + "/presets.json"}):
                status = ug.main(["pick", "--role", role, *(["--cap", str(cap)] if cap is not None else []), *extra])
            return status, out.getvalue(), err.getvalue()

    def test_picks_largest_fraction_and_prints_flags_and_reasons(self):
        status, out, err = self.invoke()
        self.assertEqual((status, out.strip()), (0, "--agent claude --model sonnet --effort medium"))
        for provider in ("claude", "other", "ungated", "antigravity"):
            self.assertIn(provider, err)

    def test_ranks_by_fraction_of_auto_cap_rather_than_absolute_room(self):
        status, out, _ = self.invoke(claude=44, other=81, other_baseline=80, cap=None, extra=("--json",))
        result = json.loads(out)
        claude, other = result["candidates"][:2]
        self.assertGreater(claude["headroom"], other["headroom"])
        self.assertEqual((status, result["selected"]["provider"]), (0, "claude"))

    def test_near_tie_keeps_the_preset_provider_whichever_reads_higher(self):
        # Readings 1 point apart in either direction must not flip the pick (issue 107).
        for claude, other in ((44, 44), (45, 44), (44, 45), (46, 44)):
            with self.subTest(claude=claude, other=other):
                self.assertIn("--agent claude", self.invoke(claude=claude, other=other, cap=None)[1])

    def test_a_clearly_lower_reading_elsewhere_does_not_switch_but_a_blocked_first_entry_does(self):
        self.assertIn("--agent claude", self.invoke(claude=60, other=44, cap=None)[1])
        self.assertIn("--agent other", self.invoke(claude=95, other=44, cap=None)[1])

    def test_ties_keep_chain_order_and_reserve_can_block_all_gated_providers(self):
        self.assertIn("--agent claude", self.invoke(other=44)[1])
        self.assertIn("--agent antigravity", self.invoke(claude=94, other=94, running=1)[1])   # no reading is allowed

    def test_pinned_roles_keep_first_allowed_entry(self):
        for role, pin in (("elon", False), ("custom", True)):
            with self.subTest(role):
                self.assertIn("--agent claude", self.invoke(role=role, pin=pin)[1])
                self.assertIn("--agent other", self.invoke(role=role, pin=pin, claude=95)[1])
        # release-manager is a Gemini-first work role (#3106).
        self.assertIn("--agent antigravity", self.invoke(role="release-manager", pin=False)[1])

    def test_review_excludes_family_even_for_pinned_roles(self):
        self.assertIn("--agent claude", self.invoke(extra=("--avoid-family", "gpt"))[1])
        self.assertIn("--agent other", self.invoke(role="elon", extra=("--avoid-family", "claude"))[1])
        # Claude models on both ungated providers are also excluded.
        chain = [{"provider": "claude", "model": "opus"},
                 {"provider": "ungated", "model": "claude-opus"},
                 {"provider": "antigravity", "model": "claude-opus"}]
        status, out, err = self.invoke(chain=chain, claude=95, extra=("--avoid-family", "claude"))
        self.assertEqual((status, out), (4, ""))
        self.assertIn(ug.local(FUT), err)
        chain = [{"provider": "ungated", "model": "gpt-test"}]
        self.assertEqual(self.invoke(chain=chain, extra=("--avoid-family", "gpt"))[0], 4)

    def test_ungated_is_only_a_last_resort_and_unknown_does_not_prove_blocked(self):
        self.assertIn("--agent other", self.invoke(claude=95)[1])
        self.assertIn("--agent antigravity", self.invoke(claude=95, other=95)[1])   # no reading is allowed
        self.assertIn("--agent antigravity", self.invoke(claude=None, other=95)[1])
        self.assertIn("--agent antigravity", self.invoke(extra=("--avoid-family", "gpt"), claude=None)[1])

    def test_unknown_role_uses_default_chain_and_models_from_file(self):
        status, out, _ = self.invoke(role="unlisted", default=True, claude=41)
        self.assertEqual((status, out.strip()), (0, "--agent other --model gpt-test --effort low"))

    def test_json_includes_selection_headroom_and_every_candidate(self):
        status, out, _ = self.invoke(extra=("--json",), running=2)
        result = json.loads(out)
        self.assertEqual((status, result["selected"]["provider"], result["selected"]["headroom"]),
                         (0, "claude", 49.0))
        self.assertEqual(len(result["candidates"]), 4)

    def test_no_allowed_entry_reports_earliest_reset_and_exit_three_in_json(self):
        chain = [{"provider": "claude", "model": "opus"}, {"provider": "other", "model": "gpt-test"}]
        status, out, _ = self.invoke(chain=chain, claude=96, other=95, extra=("--json",))
        result = json.loads(out)
        self.assertEqual((status, result["selected"], result["blocked_until"]),
                         (3, None, FUT))

    def test_reviewer_avoid_claude_ignores_a_family_the_table_does_not_list(self):
        # The verifier table (#1305) lists gemini and grok for a Claude builder, so a gpt entry never verifies.
        status, out, _ = self.invoke(role="reviewer", chain=REVIEWER_CHAIN, claude=95, other=44,
                                     extra=("--avoid-family", "claude"))
        self.assertEqual((status, out.strip()), (0, "--agent antigravity --model gemini-3.8-flash"))

    def test_reviewer_avoid_claude_picks_antigravity_flash_when_other_blocked(self):
        pools = {"gemini-flash": {"pct": 5, "resets_at": FUT, "observed_at": NOW}}
        with tempfile.TemporaryDirectory() as t, \
                mock.patch.dict(ug.READERS, {"antigravity": lambda: pools, "other": lambda: {"pct": 96, "resets_at": FUT, "observed_at": NOW}}), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            presets = {"default_chain": ["other", "ungated", "antigravity"],
                       "roles": {"reviewer": {"chain": REVIEWER_CHAIN, "tier": "workhorse"}}}
            with open(t + "/presets.json", "w") as f:
                json.dump(presets, f)
            for provider, pct in (("claude", 95), ("other", 96)):
                with open(t + "/" + provider + ".json", "w") as f:
                    json.dump({"v": ug.STATE_VERSION, "date": ug.datetime.fromtimestamp(NOW).strftime("%Y-%m-%d"),
                               "baseline": 40, "resets_at": FUT}, f)
                if provider == "claude":
                    with open(t + "/claude-rate-limits.json", "w") as f:
                        json.dump({"seven_day": {"used_percentage": pct, "resets_at": FUT},
                                   "_written_at": NOW}, f)
            with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": t + "/presets.json"}):
                with mock.patch.object(ug, "STATE", t):
                    status = ug.main(["pick", "--role", "reviewer", "--avoid-family", "claude"])
        self.assertEqual(status, 0)
        self.assertIn("--agent antigravity --model gemini-3.8-flash", out.getvalue().strip())

    def test_reviewer_avoid_claude_nothing_when_all_cross_family_blocked(self):
        status, out, err = self.invoke(role="reviewer", chain=REVIEWER_CHAIN, claude=95, other=96,
                                       extra=("--avoid-family", "claude"))
        self.assertEqual((status, out), (0, "--agent antigravity --model gemini-3.8-flash\n"))  # no reading is allowed

    def test_reviewer_preset_chain_models(self):
        path = os.path.join(os.path.dirname(__file__), "..", "..", ".orca", "presets.json")
        with open(path) as f:
            chain = json.load(f)["roles"]["reviewer"]["chain"]
        self.assertEqual([(e["provider"], e["model"]) for e in chain],
                         [("claude", "sonnet"), ("antigravity", "gemini-4-neon-high")])
        self.assertEqual({ug.family(e) for e in chain}, {"gemini", "claude"})

    def test_light_preset_picks_antigravity_model_the_cli_lists(self):
        # #2120, #2727: the Light chain names a model id agy lists (gemini-helium-high).
        path = os.path.join(os.path.dirname(__file__), "..", "..", ".orca", "presets.json")
        listed = {"gemini-helium-high", "gemini-3.8-flash-high", "gemini-3.8-flash-medium", "gemini-3.8-flash-low"}
        def fake_run(provider, *a, **k):
            verdict = "blocked" if provider == "claude" else "allowed"
            return {"provider": provider, "verdict": verdict, "ceiling": 95, "weekly_used": 10}
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=listed):
            result = ug.pick("fullstack-dev-small", "claude", None, 95, 1)
        self.assertEqual((result["selected"]["provider"], result["selected"]["model"]),
                         ("antigravity", "gemini-helium-high"))

    def test_claude_authored_pr_reviewer_pick_omits_grok_and_uses_antigravity(self):
        path = os.path.join(os.path.dirname(__file__), "..", "..", ".orca", "presets.json")
        def fake_run(provider, *a, **k):
            verdict = "allowed" if provider == "antigravity" else "blocked"
            return {"provider": provider, "verdict": verdict, "ceiling": 95, "weekly_used": 10}
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            result = ug.pick("reviewer", "claude", None, 95, 1, avoid_provider="claude")
        self.assertEqual((result["selected"]["provider"], result["selected"]["model"]),
                         ("antigravity", "gemini-4-neon-high"))
        self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

        def only_grok_allowed(provider, *a, **k):
            verdict = "allowed" if provider == "grok" else "blocked"
            return {"provider": provider, "verdict": verdict, "ceiling": 95, "weekly_used": 10}
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                mock.patch.object(ug, "run", side_effect=only_grok_allowed), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            blocked = ug.pick("reviewer", "claude", None, 95, 1, avoid_provider="claude")
        self.assertEqual((blocked["selected"], blocked["queue"]), (None, True))

    def test_grok_authored_pr_reviewer_pick_is_claude(self):
        path = os.path.join(os.path.dirname(__file__), "..", "..", ".orca", "presets.json")
        def fake_run(provider, *a, **k):
            return {"provider": provider, "verdict": "allowed", "ceiling": 95, "weekly_used": 10}
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            result = ug.pick("reviewer", "grok", None, 95, 1)
        self.assertEqual(ug.family(result["selected"]), "claude")

    def test_cursor_composer_is_its_own_family(self):
        self.assertEqual(ug.family({"provider": "cursor", "model": "composer-2.5"}), "composer")

    def test_no_preset_lists_an_unapproved_cursor_model(self):
        path = os.path.join(os.path.dirname(__file__), "..", "..", ".orca", "presets.json")
        with open(path) as f:
            roles = json.load(f)["roles"]
        bad = [(r, e["model"]) for r, v in roles.items() for e in v.get("chain", [])
               if e["provider"] == "cursor" and e["model"] not in ug.CURSOR_MODELS]
        self.assertEqual(bad, [])


class CursorComposerOnly(unittest.TestCase):
    """Owner 2026-11-09: Cursor builds only on grok-4.7-high, so pick never selects an unapproved Cursor model."""
    CHAIN = [{"provider": "cursor", "model": "gpt-5.6-sol-high"},
             {"provider": "cursor", "model": "claude-sonnet-5-5-medium"},
             {"provider": "cursor", "model": "grok-4.7-high"}]

    def test_pick_never_returns_a_cursor_entry(self):
        def row(provider, *_, **__):
            if provider == "grok":
                return GROK_BUSY
            return {"verdict": "allowed", "ceiling": 95, "weekly_used": 10}
        with mock.patch.object(ug, "role_chain", return_value=(self.CHAIN, False)), \
                mock.patch.object(ug, "run", side_effect=row), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            result = ug.pick("fullstack-dev", None, None, 95, 0)
        self.assertTrue(all(c["provider"] != "cursor" for c in result["candidates"]))
        self.assertEqual((result["selected"], result["queue"]), (None, True))  # Grok is at its host cap


class PickOrder(unittest.TestCase):
    def setUp(self):
        pinned = claude_ceiling_95()  # fixtures below sit around 95
        pinned.start()
        self.addCleanup(pinned.stop)

    def test_show_orders_by_fraction_with_unknown_providers_last(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: {"pct": 31.0, "resets_at": FUT, "observed_at": NOW}}), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            ug.main(["show"])
        self.assertEqual(out.getvalue().splitlines()[-1],
                         "pick order now: claude 64.0 pts/day, grok allowed (0 running), antigravity/claude GetUserStatus returned no fresh valid pool quota, antigravity/gemini-flash GetUserStatus returned no fresh valid pool quota, antigravity/gemini-pro GetUserStatus returned no fresh valid pool quota")

    def test_show_handles_a_stale_weekly_ceiling_without_daily_numbers(self):
        reading = {"pct": 96, "resets_at": FUT, "observed_at": NOW - ug.MAX_AGE - 1}
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: reading}), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(ug.main(["show"]), 0)
        self.assertIn("unknown", out.getvalue())
        self.assertNotIn("blocked", out.getvalue())


class RealReadingPolicy(unittest.TestCase):
    def setUp(self):
        module_spec = importlib.util.spec_from_file_location("real_gate", spec.origin)
        self.gate = importlib.util.module_from_spec(module_spec)
        module_spec.loader.exec_module(self.gate)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.gate.STATE = self.tmp.name

    def test_cursor_opaque_app_token_reports_dashboard_without_inventing_usage(self):
        import sqlite3, urllib.request
        gate = self.gate
        with mock.patch.object(gate, "HOME", self.tmp.name), \
                mock.patch.object(gate.sys, "platform", "darwin"), \
                mock.patch.object(gate.subprocess, "run", return_value=mock.Mock(returncode=44, stdout="")), \
                mock.patch.object(urllib.request, "urlopen") as fetch, \
                contextlib.redirect_stdout(io.StringIO()) as out:
            db = self.tmp.name + "/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
            os.makedirs(os.path.dirname(db))
            con = sqlite3.connect(db)
            con.execute("create table ItemTable (key text, value text)")
            # Redacted real credential shape: opaque string, not a JWT with a sub.
            con.execute("insert into ItemTable values (?, ?)",
                        ("cursorAuth/accessToken", "redacted-opaque-token"))
            con.commit()
            con.close()
            self.assertEqual(gate.main(["check", "--provider", "cursor", "--model", "grok-4.7-high"]), 4)
            row = json.loads(out.getvalue())
            self.assertEqual(row["verdict"], "unknown")
            self.assertIn("read the Cursor dashboard", row["reason"])
            self.assertNotIn("weekly_used", row)
            self.assertNotIn("redacted-opaque-token", out.getvalue())
            fetch.assert_not_called()

    def test_stale_ceiling_refresh_can_allow_and_never_infers_zero_after_reset(self):
        gate = self.gate
        old = {"pct": 99, "resets_at": NOW - 1, "observed_at": NOW - 600}
        new = {"pct": 3, "resets_at": FUT, "observed_at": NOW}
        with mock.patch.dict(gate.READERS, {"claude": lambda: old}), \
                mock.patch.object(gate, "refresh_reading", return_value=new) as refresh, \
                mock.patch.object(gate, "live_workers", return_value=rows(0)):
            result = gate.run("claude", 1, 95, now=NOW)
        refresh.assert_called_once_with("claude")
        self.assertEqual((result["verdict"], result["weekly_used"]), ("allowed", 3))
        self.assertEqual(result["source"], "https://api.anthropic.com/api/oauth/usage seven_day")

    def test_failed_refresh_is_unknown_with_exact_source_age_and_no_invented_number(self):
        gate = self.gate
        old = {"pct": 99, "resets_at": FUT, "observed_at": NOW - 1200}
        with mock.patch.dict(gate.READERS, {"claude": lambda: old}), \
                mock.patch.object(gate, "refresh_reading", side_effect=TimeoutError("secret response")):
            result = gate.run("claude", None, 95, now=NOW)
        self.assertEqual(result["verdict"], "unknown")
        self.assertEqual(result["reading_age_min"], 20)
        self.assertIn("api.anthropic.com/api/oauth/usage", result["source"])
        self.assertIn("TimeoutError", result["reason"])
        self.assertNotIn("weekly_used", result)
        self.assertNotIn("secret", json.dumps(result))

    def test_missing_reading_refresh_can_block_only_on_real_week_plus_full_reserve(self):
        gate = self.gate
        with mock.patch.dict(gate.READERS, {"claude": lambda: None}), \
                mock.patch.object(gate, "refresh_reading", return_value={"pct": 93, "resets_at": FUT, "observed_at": NOW}), \
                mock.patch.object(gate, "read_claude_json", return_value={}), \
                mock.patch.object(gate, "live_workers", return_value=rows(2)):
            result = gate.run("claude", .1, 95, now=NOW)
        self.assertEqual((result["verdict"], result["reserve"], result["reason"]), ("blocked", 2, "weekly ceiling"))

    def test_fresh_reading_does_not_refresh_and_invalid_numbers_never_decide(self):
        gate = self.gate
        for pct in (float('nan'), float('inf'), -1, 101):
            self.assertIsNone(gate.fresh({"pct": pct, "observed_at": NOW}, NOW))
        with mock.patch.dict(gate.READERS, {"claude": lambda: {"pct": 90, "observed_at": NOW, "resets_at": FUT}}), \
                mock.patch.object(gate, "refresh_reading") as refresh, \
                mock.patch.object(gate, "live_workers", return_value=rows(0)):
            result = gate.run("claude", None, 95, now=NOW)
        refresh.assert_not_called()
        self.assertEqual(result["verdict"], "allowed")
        self.assertIn("claude-rate-limits.json", result["source"])

    def test_broken_local_reader_refreshes_instead_of_crashing(self):
        gate = self.gate
        with mock.patch.dict(gate.READERS, {"claude": mock.Mock(side_effect=ValueError("bad local data"))}), \
                mock.patch.object(gate, "claude_refresh", return_value={"pct": 20, "observed_at": NOW}), \
                mock.patch.object(gate, "live_workers", return_value=rows(0)):
            self.assertEqual(gate.run("claude", None, 95, now=NOW)["verdict"], "allowed")

    def test_refresh_age_uses_the_clock_after_provider_response(self):
        gate = self.gate
        with mock.patch.dict(gate.READERS, {"claude": lambda: None}), \
                mock.patch.object(gate, "refresh_reading", return_value={"pct": 20, "observed_at": NOW + 10}), \
                mock.patch.object(gate.time, "time", side_effect=[NOW, NOW, NOW + 10]), \
                mock.patch.object(gate, "live_workers", return_value=rows(0)):
            result = gate.run("claude", None, 95)
        self.assertEqual((result["verdict"], result["reading_age_min"]), ("allowed", 0))

    def test_claude_refresh_prefers_keychain_when_the_file_token_expired(self):
        import subprocess, urllib.request
        gate = self.gate
        gate.HOME = self.tmp.name
        os.makedirs(self.tmp.name + '/.claude')
        with open(self.tmp.name + '/.claude/.credentials.json', 'w') as f:
            json.dump({'claudeAiOauth':{'accessToken':'expired', 'expiresAt':1000}}, f)
        keychain = mock.Mock(stdout=json.dumps({'claudeAiOauth':{'accessToken':'fresh'}}))
        body = io.StringIO(json.dumps({'seven_day':{'utilization':42, 'resets_at':FUT}}))
        with mock.patch.object(gate.sys, 'platform', 'darwin'), \
                mock.patch.object(subprocess, 'run', return_value=keychain), \
                mock.patch.object(urllib.request, 'urlopen', return_value=body) as fetch:
            gate.claude_refresh()
        self.assertEqual(fetch.call_args.args[0].get_header('Authorization'), 'Bearer fresh')

    def test_claude_refresh_renews_an_expired_token_on_a_host_without_keychain(self):
        import urllib.request
        gate = self.gate
        gate.HOME = self.tmp.name
        os.makedirs(self.tmp.name + '/.claude')
        path = self.tmp.name + '/.claude/.credentials.json'
        with open(path, 'w') as f:
            json.dump({'claudeAiOauth':{'accessToken':'expired', 'expiresAt':1000}}, f)
        def renew(args, **kwargs):
            with open(path, 'w') as f:
                json.dump({'claudeAiOauth':{'accessToken':'renewed', 'expiresAt':(time.time() + 7200) * 1000}}, f)
        body = io.StringIO(json.dumps({'seven_day':{'utilization':42, 'resets_at':FUT}}))
        with mock.patch.object(gate.sys, 'platform', 'linux'), \
                mock.patch.object(gate.subprocess, 'run', side_effect=renew) as run, \
                mock.patch.object(urllib.request, 'urlopen', return_value=body) as fetch:
            reading = gate.claude_refresh()
        self.assertEqual(run.call_args.args[0][:2], ['claude', '-p'])
        self.assertEqual(fetch.call_args.args[0].get_header('Authorization'), 'Bearer renewed')
        self.assertEqual(reading['pct'], 42)

    def test_claude_refresh_uses_own_usage_response(self):
        import urllib.request
        gate = self.gate
        gate.HOME = self.tmp.name
        os.makedirs(self.tmp.name + '/.claude')
        with open(self.tmp.name + '/.claude/.credentials.json', 'w') as f:
            json.dump({'claudeAiOauth':{'accessToken':'synthetic'}}, f)
        body = io.StringIO(json.dumps({'seven_day':{'utilization':42, 'resets_at':FUT}}))
        with mock.patch.object(urllib.request, 'urlopen', return_value=body) as fetch:
            reading = gate.claude_refresh()
        self.assertEqual(reading['pct'], 42)
        self.assertEqual(fetch.call_args.args[0].full_url, 'https://api.anthropic.com/api/oauth/usage')

    def orca_stub(self, runs, workers, run_pages=None):
        """subprocess.run stand-in. workers maps a Run id (or None for no --run) to {cursor or None: result}."""
        calls = []
        def run(args, **kwargs):
            calls.append(args)
            cursor = args[args.index('--cursor') + 1] if '--cursor' in args else None
            if 'run-list' in args:
                result = (run_pages or {None: runs})[cursor]
            else:
                result = workers[args[args.index('--run') + 1] if '--run' in args else None][cursor]
            return mock.Mock(stdout=json.dumps({'ok': True, 'result': result}))
        return run, calls

    LIVE = {'terminalState': 'retained', 'dispatchStatus': 'dispatched',
            'projection': {'provider': {'id': 'cursor'}, 'liveness': {'verdict': 'live'}}}
    DONE = {'terminalState': 'retained', 'dispatchStatus': 'completed', 'projection': {'provider': {'id': 'cursor'}}}

    def test_running_reserve_includes_retained_live_workers_on_later_pages(self):
        gate = self.gate
        run, calls = self.orca_stub({'runs': [{'id': 'run_a'}]}, {'run_a': {
            None: {'workers': [], 'page': {'hasMore': True, 'nextCursor': 'page2'}},
            'page2': {'workers': [self.LIVE, self.DONE], 'page': {'hasMore': False}}}})
        with mock.patch.object(gate.subprocess, 'run', side_effect=run):
            self.assertEqual(gate.running_workers('cursor'), 1)
        self.assertTrue(any('page2' in c for c in calls))

    def test_running_reserve_follows_top_level_next_cursor(self):
        gate = self.gate
        run, _ = self.orca_stub({'runs': [{'id': 'run_a'}]}, {'run_a': {
            None: {'workers': [], 'scope': {'source': 'flag'}, 'nextCursor': 'page2', 'warnings': []},
            'page2': {'workers': [self.LIVE, self.DONE], 'scope': {'source': 'flag'}, 'warnings': []}}})
        with mock.patch.object(gate.subprocess, 'run', side_effect=run):
            self.assertEqual(gate.running_workers('cursor'), 1)

    def test_running_reserve_counts_workers_of_every_run(self):
        gate = self.gate
        run, _ = self.orca_stub(
            {'runs': [{'id': 'run_a'}], 'nextCursor': 'runs2'}, {
                None: {None: {'workers': [], 'warnings': []}},  # the caller's Run alone sees nothing
                'run_a': {None: {'workers': [self.LIVE], 'warnings': []}},
                'run_b': {None: {'workers': [self.LIVE, self.LIVE], 'warnings': []}}},
            run_pages={None: {'runs': [{'id': 'run_a'}], 'nextCursor': 'runs2'},
                       'runs2': {'runs': [{'id': 'run_b'}]}})
        with mock.patch.object(gate.subprocess, 'run', side_effect=run):
            self.assertEqual(gate.running_workers('cursor'), 3)

    def test_running_reserve_is_unknown_on_a_partial_read(self):
        gate = self.gate
        repeat = {'workers': [self.LIVE], 'nextCursor': 'same', 'warnings': []}
        run, _ = self.orca_stub({'runs': [{'id': 'run_a'}]}, {'run_a': {None: repeat, 'same': repeat}})
        with mock.patch.object(gate.subprocess, 'run', side_effect=run):
            self.assertIsNone(gate.running_workers('cursor'))
        run, _ = self.orca_stub({'runs': [{'id': 'run_a'}]}, {'run_a': {
            None: {'workers': [self.LIVE], 'page': {'hasMore': True}}}})
        with mock.patch.object(gate.subprocess, 'run', side_effect=run):
            self.assertIsNone(gate.running_workers('cursor'))
        run, _ = self.orca_stub({'runs': [{'id': 'run_a'}], 'nextCursor': 'runs2'}, {'run_a': {None: {'workers': []}}},
                                run_pages={None: {'runs': [{'id': 'run_a'}], 'nextCursor': 'runs2'}, 'runs2': {'runs': []}})
        run_ok = run
        def fail_second_page(args, **kwargs):
            if '--cursor' in args and 'run-list' in args:
                raise RuntimeError('run-list failed')
            return run_ok(args, **kwargs)
        with mock.patch.object(gate.subprocess, 'run', side_effect=fail_second_page):
            self.assertIsNone(gate.running_workers('cursor'))


class Publish(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()  # this host's real readings and account never leak in
        self.addCleanup(tmp.cleanup)
        for name in ("STATE", "HOME"):
            patcher = mock.patch.object(ug, name, tmp.name)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.reading = {"pct": 42.0, "resets_at": FUT, "observed_at": NOW}
        self.sent = []

    def publish(self, reading, hours_left=5, scp_code=0, orca=None):
        def scp(cmd, **kw):
            self.sent.append((cmd[-1], open(cmd[-2]).read()))
            return mock.Mock(returncode=scp_code)
        token = {"claudeAiOauth": {"accessToken": "secret", "expiresAt": (NOW + hours_left * 3600) * 1000}}
        self.run = mock.Mock(side_effect=scp)
        with mock.patch.object(ug, "refresh_reading", return_value=reading), \
                mock.patch.object(ug, "claude_reading", return_value=orca), \
                mock.patch.object(ug, "claude_credentials", return_value=token), \
                mock.patch.object(ug.subprocess, "run", self.run), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stderr(io.StringIO()):
            return ug.publish(["runner-a", "runner-b"])

    def test_sends_numbers_only_to_every_host(self):
        self.assertEqual(self.publish(self.reading), 0)
        self.assertEqual(sorted(to for to, _ in self.sent), ["runner-%s:.claude/state/usage-gate/claude-rate-limits.json" % h for h in "ab"])
        body = json.loads(self.sent[0][1])
        self.assertEqual(body["_written_at"], NOW)
        self.assertEqual(body["seven_day"], {"used_percentage": 42.0, "resets_at": FUT})
        # org_uuid may be present (not a secret); no other keys allowed
        allowed = {"_written_at", "seven_day", "org_uuid"}
        self.assertLessEqual(set(body.keys()), allowed)
        self.assertNotIn("secret", self.sent[0][1])

    def test_copied_file_reads_as_fresh_on_the_runner(self):
        self.publish(self.reading)
        with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
            f.write(self.sent[0][1]); f.flush()
            self.assertEqual(ug.fresh(ug.claude_reading(f.name), NOW + ug.MAX_AGE - 1)["pct"], 42.0)

    def test_no_fresh_reading_sends_nothing(self):
        self.assertEqual(self.publish(None), 4)
        self.assertEqual(self.sent, [])

    def test_failed_copy_is_reported(self):
        self.assertEqual(self.publish(self.reading, scp_code=1), 1)

    def test_renews_a_token_with_under_an_hour_left(self):
        self.publish(self.reading, hours_left=0.5)
        self.assertEqual(self.run.call_args_list[0].args[0][:2], ["claude", "-p"])

    def test_a_fresh_orca_reading_skips_the_token_renewal(self):
        self.assertEqual(self.publish(None, hours_left=0.5, orca=self.reading), 0)
        self.assertEqual([c.args[0][0] for c in self.run.call_args_list], ["scp", "scp"])
        self.assertEqual(json.loads(self.sent[0][1])["seven_day"]["used_percentage"], 42.0)

    def test_a_stale_orca_reading_still_renews_the_token(self):
        stale = {**self.reading, "observed_at": NOW - 2 * ug.MAX_AGE}
        self.publish(self.reading, hours_left=0.5, orca=stale)
        self.assertEqual(self.run.call_args_list[0].args[0][:2], ["claude", "-p"])

    def test_copies_to_every_host_in_parallel(self):
        both_started = threading.Barrier(2, timeout=5)

        def scp(cmd, **kw):
            both_started.wait()  # breaks unless the second copy starts while the first is running
            return mock.Mock(returncode=0)
        with mock.patch.object(ug, "claude_reading", return_value=self.reading), \
                mock.patch.object(ug.subprocess, "run", side_effect=scp), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            self.assertEqual(ug.publish(["runner-a", "runner-b"]), 0)

    def test_leaves_a_healthy_token_alone(self):
        self.publish(self.reading)
        self.assertEqual(self.run.call_args_list[0].args[0][0], "scp")

    def test_reading_stays_usable_for_15_minutes(self):
        self.assertEqual(ug.MAX_AGE, 15 * 60)


class PresetLinkTests(unittest.TestCase):
    """Owner 2026-11-06: starting a worker repairs a host whose preset copy drifted from dotfiles."""

    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.home = t.name
        os.makedirs(self.home + "/dotfiles/.orca")
        os.makedirs(self.home + "/.orca")
        self.src = self.home + "/dotfiles/.orca/presets.json"
        self.dest = self.home + "/.orca/presets.json"
        with open(self.src, "w") as f:
            f.write("new")
        patcher = mock.patch.object(ug, "HOME", self.home)
        patcher.start()
        self.addCleanup(patcher.stop)
        env = mock.patch.dict(os.environ)
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("USAGE_GATE_PRESETS", None)

    def test_a_stale_copy_becomes_a_link_and_is_kept_as_a_backup(self):
        with open(self.dest, "w") as f:
            f.write("old")
        ug.link_presets()
        self.assertTrue(os.path.islink(self.dest))
        self.assertEqual(open(self.dest).read(), "new")
        backups = [n for n in os.listdir(self.home + "/.orca") if ".bak-" in n]
        self.assertEqual([open(self.home + "/.orca/" + n).read() for n in backups], ["old"])

    def test_a_missing_copy_becomes_a_link(self):
        ug.link_presets()
        self.assertEqual(os.readlink(self.dest), self.src)

    def test_a_correct_link_is_left_alone(self):
        os.symlink(self.src, self.dest)
        ug.link_presets()
        self.assertEqual(os.listdir(self.home + "/.orca"), ["presets.json"])

    def test_a_worker_start_check_repairs_the_host(self):
        with mock.patch.object(ug, "READERS", {}), contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            try:
                ug.main(["check", "--provider", "claude"])
            except (SystemExit, KeyError):
                pass
        self.assertEqual(os.readlink(self.dest), self.src)

    def test_a_test_preset_path_turns_it_off(self):
        os.environ["USAGE_GATE_PRESETS"] = self.home + "/other.json"
        ug.link_presets()
        self.assertFalse(os.path.lexists(self.dest))


FIXTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")
HERE = os.path.dirname(os.path.abspath(__file__))


def served(stdout_for):
    return mock.patch.object(ug.subprocess, "run", side_effect=lambda args, **kw: mock.Mock(stdout=stdout_for(args)))


class Reserve987(unittest.TestCase):
    """Owner decision 4 (#987): the running count works on today's worker-list shape; strong models hold 2."""

    def sample(self):
        with open(FIXTURES + "/orca-worker-list.json") as f:
            return f.read()

    def count(self, provider):
        def stdout(args):
            return json.dumps({"ok": True, "result": {"runs": [{"id": "run_a"}]}}) if "run-list" in args else self.sample()
        with mock.patch.object(ug, "live_workers", real_live_workers), served(stdout):
            return ug.running_workers(provider)

    def test_counts_live_workers_in_a_real_captured_worker_list(self):
        self.assertNotIn("projection", self.sample())  # today's shape has no projection field
        self.assertEqual((self.count("claude"), self.count("cursor")), (3, 0))  # exited rows do not count

    def test_strong_models_reserve_two_points_and_others_one(self):
        with tempfile.TemporaryDirectory() as t:
            for dispatch, model in (("ctx_a", "opus"), ("ctx_b", "sonnet"), ("ctx_c", "gemini-4-neon-high")):
                with open(f"{t}/{dispatch}.json", "w") as f:
                    json.dump({"dispatchId": dispatch, "agent": "claude", "model": model}, f)
            workers = [{"dispatchId": d} for d in ("ctx_a", "ctx_b", "ctx_c", "ctx_unknown")]
            with mock.patch.object(ug, "LAUNCHES", t), mock.patch.object(ug, "live_workers", return_value=workers):
                self.assertEqual(ug.running_reserve("claude"), (4, 2 + 1 + 2 + 1))
                self.assertEqual(ug.running_reserve("claude", 1.0), (4, 4.0))  # --reserve N is flat

    def test_reserve_comes_from_the_config_file(self):
        self.assertEqual(ug.load_config()["reserve_points"], {"strong": 2, "other": 1})
        self.assertEqual(ug.worker_weight({"model": "opus"}), 2.0)
        self.assertEqual(ug.worker_weight({"model": "grok-4.7-high"}), 1.0)


class Ceilings987(unittest.TestCase):
    """Owner decision 3 (#987): one committed config, per provider ceilings."""

    def test_config_holds_the_owner_ceilings(self):
        self.assertEqual([ug.ceiling_for(p, "elon") for p in ("claude", "cursor", "antigravity")], [99, 100, 95])
        self.assertEqual([ug.ceiling_for(p) for p in ("claude", "cursor", "antigravity")], [99, 100, 90])  # #2515
        with open(os.path.join(HERE, "..", "usage-gate.config.json")) as f:
            self.assertEqual(json.load(f)["ceilings"], {"claude": 99, "cursor": 100, "antigravity": 95})

    def test_cursor_runs_to_100_and_never_shows_negative_headroom(self):
        row = {"verdict": "blocked", "weekly_used": 100, "ceiling": ug.ceiling_for("cursor"), "reserve": 2}
        self.assertEqual(ug.headroom(row), (0.0, 0.0))
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"cursor": lambda: {"pct": 98, "resets_at": FUT, "observed_at": NOW}}), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            self.assertEqual(ug.run("cursor", 99, None)["verdict"], "allowed")
            self.assertEqual(ug.run("claude", 99, None)["verdict"], "unknown")  # claude has its own ceiling, no reading

    def test_check_uses_each_providers_ceiling_and_the_flag_overrides_it(self):
        for provider, pct, ceiling_flag, expected in (("claude", 99, [], 3), ("claude", 98, [], 0), ("cursor", 96, [], 0),
                                                       ("cursor", 96, ["--ceiling", "95"], 3)):
            with self.subTest(provider=provider, flag=ceiling_flag), tempfile.TemporaryDirectory() as t, \
                    mock.patch.object(ug, "STATE", t), mock.patch.object(ug.time, "time", return_value=NOW), \
                    mock.patch.dict(ug.READERS, {provider: lambda: {"pct": pct, "resets_at": FUT, "observed_at": NOW}}), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(ug.main(["check", "--provider", provider, *ceiling_flag]), expected)

    def test_cursor_today_is_not_read_from_a_fake_midnight_baseline(self):
        # A state file from before the baseline rules held baseline 0 for a cycle that began days ago.
        old = {"date": "d1", "baseline": 0.0, "resets_at": FUT}
        reading = {"pct": 100.0, "resets_at": FUT, "observed_at": NOW, "began_at": NOW - 5 * 86400}
        _, detail, state = ug.decide(reading, old, "d1", NOW, None, 100)
        self.assertEqual((detail["today_used"], state["baseline"]), (0.0, 100.0))
        # A reset that moved mid day for a cycle that began before today is no zero baseline either.
        moved = {"v": ug.STATE_VERSION, "date": "d1", "baseline": 50.0, "resets_at": FUT + 7200}
        _, detail, _ = ug.decide({**reading, "pct": 60.0}, moved, "d1", NOW, None, 100)
        self.assertEqual(detail["today_used"], 0.0)
        # A cycle that began today does start from zero.
        fresh_cycle = {**reading, "pct": 3.0, "began_at": ug.local_midnight(NOW) + 60}
        _, detail, _ = ug.decide(fresh_cycle, moved, "d1", NOW, None, 100)
        self.assertEqual(detail["today_used"], 3.0)


class MissingReading987(unittest.TestCase):
    """Owner decision 1 (#987): last good reading under 2 hours old and 10 points under the ceiling, else block."""

    def setUp(self):
        pinned = claude_ceiling_95()  # fixtures below sit around 95
        pinned.start()
        self.addCleanup(pinned.stop)

    def check(self, last_pct, age_min, ceiling_flag=()):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: None}), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            with open(t + "/claude.last-good.json", "w") as f:
                json.dump({"pct": last_pct, "resets_at": FUT, "observed_at": NOW - age_min * 60}, f)
            return ug.run("claude", None, None)

    def test_recent_reading_with_room_is_used_and_noted(self):
        row = self.check(60, 119)
        self.assertEqual((row["verdict"], row["weekly_used"], row["carried"]), ("allowed", 60, True))
        self.assertIn("last good", row["note"])
        self.assertEqual(row["reading_age_min"], 119)

    def test_old_reading_blocks(self):
        row = self.check(60, 121)
        self.assertEqual(row["verdict"], "unknown")
        self.assertIn("last good reading 121m old", row["reason"])
        self.assertEqual(row["headroom"], 35)  # fleet-watch weighs this against its notice threshold

    def test_reading_within_10_points_of_the_ceiling_blocks(self):
        self.assertEqual(self.check(86, 5)["verdict"], "unknown")
        self.assertEqual(self.check(85, 5)["verdict"], "allowed")

    def test_a_fresh_reading_is_remembered_for_the_next_outage(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                mock.patch.dict(ug.READERS, {"claude": lambda: {"pct": 42, "resets_at": FUT, "observed_at": NOW}}), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            ug.run("claude", None, None)
            self.assertEqual(json.load(open(t + "/claude.last-good.json"))["pct"], 42)


class DailyCap987(unittest.TestCase):
    """Owner decision 2 (#987): the daily cap blocks automatic starts only."""
    ST = {"v": ug.STATE_VERSION, "date": "d1", "baseline": 40, "resets_at": FUT}

    def test_automatic_start_past_the_cap_is_blocked_until_midnight(self):
        verdict, detail, _ = ug.decide(D(52), self.ST, "d1", NOW, 12, 95, auto=True)
        self.assertEqual((verdict, detail["reason"]), ("blocked", "daily cap"))
        self.assertEqual(ug.blocked_until(detail, NOW), ug.next_midnight(NOW))

    def test_manual_start_past_the_cap_only_gets_a_note(self):
        verdict, detail, _ = ug.decide(D(52), self.ST, "d1", NOW, 12, 95)
        self.assertEqual((verdict, detail["note"]), ("allowed", "pacing: prefer a lighter model"))

    def test_automatic_start_under_the_cap_is_allowed(self):
        self.assertEqual(ug.decide(D(51), self.ST, "d1", NOW, 12, 95, auto=True)[0], "allowed")

    def test_the_auto_flag_reaches_check_and_pick(self):
        def go(*argv):
            with tempfile.TemporaryDirectory() as t, mock.patch.object(ug, "STATE", t), \
                    mock.patch.object(ug.time, "time", return_value=NOW), \
                    mock.patch.dict(ug.READERS, {"cursor": lambda: {"pct": 52, "resets_at": FUT, "observed_at": NOW}}), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                with open(t + "/cursor.json", "w") as f:
                    json.dump({**self.ST, "date": ug.datetime.fromtimestamp(NOW).strftime("%Y-%m-%d")}, f)
                return ug.main(list(argv)), out.getvalue()
        self.assertEqual(go("check", "--provider", "cursor", "--cap", "12")[0], 0)
        status, out = go("check", "--provider", "cursor", "--cap", "12", "--auto")
        self.assertEqual((status, json.loads(out)["reason"]), (3, "daily cap"))

    def test_pick_marks_an_automatic_start(self):
        seen = []
        def row(provider, cap, ceiling, **kw):
            seen.append(kw["auto"])
            return {"verdict": "blocked", "reason": "daily cap", "ceiling": 95, "weekly_used": 52}
        with mock.patch.object(ug, "role_chain", return_value=([{"provider": "claude", "model": "opus"}], False)), \
                mock.patch.object(ug, "is_builder_role", return_value=False), mock.patch.object(ug, "run", side_effect=row):
            result = ug.pick("architect-pm", None, None, None, None, None, True)
        self.assertEqual((seen, result["selected"], result["candidates"][0]["reason"]), ([True], None, "daily cap"))


class Pace987(unittest.TestCase):
    """Owner 2026-11-16: every role takes the first allowed chain entry; pace never reorders the pick."""
    CHAIN = [{"provider": "claude", "model": "sonnet"}, {"provider": "cursor", "model": "grok-4.7-high"}]

    def rows(self, provider, cap, ceiling, **kw):
        if provider == "grok":
            return GROK_BUSY
        # claude: 40 points for 5 days (8/day). cursor: 20 points resetting in half a day (40/day).
        pct, resets = (55, NOW + 5 * 86400) if provider == "claude" else (80, NOW + 43200)
        return {"verdict": "allowed", "ceiling": 95 if provider == "claude" else 100,
                "weekly_used": pct, "resets_at": resets}

    def pick(self, role, builder):
        with mock.patch.object(ug, "role_chain", return_value=(self.CHAIN, False)), \
                mock.patch.object(ug, "is_builder_role", return_value=builder), \
                mock.patch.object(ug, "run", side_effect=self.rows), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            return ug.pick(role, None, None, None, None)["selected"]["provider"]

    def test_quota_about_to_reset_does_not_outrank_the_chain_order(self):
        self.assertEqual(self.pick("qa-sdet-like", False), "claude")

    def test_builder_roles_keep_the_fixed_order_and_cursor_last(self):
        self.assertEqual(self.pick("fullstack-dev", True), "claude")
        with mock.patch.object(ug, "run", side_effect=lambda provider, *a, **k: GROK_BUSY if provider == "grok" else {
                "verdict": "allowed", "ceiling": 95, "weekly_used": 95 - (90 if provider == "claude" else 1),
                "resets_at": NOW + (86400 if provider == "claude" else 5 * 86400)}), \
                mock.patch.object(ug, "role_chain", return_value=(self.CHAIN, False)), \
                mock.patch.object(ug, "is_builder_role", return_value=True), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            # claude is far ahead on pace, but a builder still takes the fixed order: Claude before Cursor
            self.assertEqual(ug.pick("fullstack-dev", None, None, None, None)["selected"]["provider"], "claude")

    def test_pace_is_headroom_per_day_with_a_floor_on_days_left(self):
        row = {"verdict": "allowed", "ceiling": 95, "weekly_used": 55, "resets_at": NOW + 2 * 86400}
        self.assertEqual(ug.pace(row, NOW), 20.0)
        soon = {**row, "resets_at": NOW + 60}
        self.assertEqual(ug.pace(soon, NOW), 40 / ug.MIN_DAYS)
        self.assertIsNone(ug.pace({"verdict": "allowed", "blind": True}, NOW))


class Banner(unittest.TestCase):
    TEXT = "Individual quota reached for claude-sonnet-5-5-high. Resets in 94h29m"

    def exhausted(self, text, path, model="gemini-3.8-flash"):
        with mock.patch.object(ug, "BANNER_FILE", path), \
                mock.patch.object(ug.sys, "stdin", io.StringIO(text)), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return ug.main(["exhausted", "--model", model]), ug.read_banners(NOW, path)

    def test_exhausted_blocks_on_the_agy_sentence_and_the_status_token(self):
        for text in ("Your AI credits balance is too low to continue.", "error: resource_exhausted (code 8)"):
            with self.subTest(text=text), tempfile.TemporaryDirectory() as t:
                self.assertEqual(self.exhausted(text, t + "/banner.json"),
                                 (0, {"gemini-flash": NOW + ug.EXHAUSTED_COOLDOWN}))

    def test_exhausted_leaves_the_pool_open_without_a_match(self):
        with tempfile.TemporaryDirectory() as t:
            self.assertEqual(self.exhausted("Review: PASS\nline 429 is fine", t + "/banner.json"), (1, {}))

    def test_exhausted_uses_the_banner_reset_time(self):
        with tempfile.TemporaryDirectory() as t:
            self.assertEqual(self.exhausted("gemini-3.8-flash quota reached. Resets in 2h", t + "/banner.json"),
                             (0, {"gemini-flash": NOW + 7200}))

    def test_other_pool_banner_blocks_that_pool_and_exits_1(self):
        text = "gemini-2.5-pro quota reached. Resets in 2h"
        with tempfile.TemporaryDirectory() as t:
            path = t + "/banner.json"
            err = io.StringIO()
            with mock.patch.object(ug, "BANNER_FILE", path), \
                    mock.patch.object(ug.sys, "stdin", io.StringIO(text)), \
                    mock.patch.object(ug.time, "time", return_value=NOW), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
                rc = ug.main(["exhausted", "--model", "gemini-3.8-flash"])
            self.assertEqual(rc, 1)
            self.assertEqual(ug.read_banners(NOW, path), {"gemini-pro": NOW + 7200})
            self.assertEqual(err.getvalue().strip(), "gemini-pro")

    def test_other_pool_banner_and_exhaustion_sentence_block_both_pools(self):
        for sentence in ("credits balance is too low", "RESOURCE_EXHAUSTED"):
            with self.subTest(sentence=sentence), tempfile.TemporaryDirectory() as t:
                text = "gemini-2.5-pro quota reached. Resets in 2h\n" + sentence
                self.assertEqual(self.exhausted(text, t + "/banner.json"),
                                 (0, {"gemini-pro": NOW + 7200,
                                      "gemini-flash": NOW + ug.EXHAUSTED_COOLDOWN}))

    def test_exhausted_reports_an_error_when_it_cannot_block(self):
        text = "RESOURCE_EXHAUSTED"
        with tempfile.TemporaryDirectory() as t:
            with open(t + "/file", "w"):
                pass
            self.assertEqual(self.exhausted(text, t + "/file/banner.json")[0], 2)
            self.assertEqual(self.exhausted(text, t + "/banner.json", model="no-pool-model"), (2, {}))

    def test_flash_banner_does_not_exhaust_pro_and_legacy_gemini_is_ignored(self):
        with tempfile.TemporaryDirectory() as t:
            path = t + "/banner.json"
            with open(path, "w") as f:
                json.dump({"gemini": FUT}, f)  # old ambiguous pool
            self.assertEqual(ug.record_quota_banner(
                "gemini-3.8-flash quota reached. Resets in 2h", NOW, path), "gemini-flash")
            with mock.patch.object(ug, "BANNER_FILE", path), \
                    mock.patch.object(ug.time, "time", return_value=NOW), \
                    mock.patch.object(ug, "antigravity_pools", return_value={
                        "gemini-pro": {"pct": 20, "resets_at": FUT, "observed_at": NOW}}):
                pools = ug.antigravity_reading()
                self.assertEqual(set(pools), {"gemini-flash", "gemini-pro"})
                self.assertEqual(ug.antigravity_result(pools, 95, NOW,
                    model="gemini-4-neon-low")["verdict"], "allowed")
                self.assertEqual(ug.antigravity_result(pools, 95, NOW,
                    model="gemini-3.8-flash")["verdict"], "blocked")

    def test_parses_pool_and_reset(self):
        self.assertEqual(ug.parse_quota_banner(self.TEXT, NOW), ("claude", NOW + 94 * 3600 + 29 * 60))
        self.assertEqual(ug.parse_quota_banner("gemini-4-neon-low quota reached, resets in 2h", NOW),
                         ("gemini-pro", NOW + 7200))
        self.assertIsNone(ug.parse_quota_banner("gemini-4 quota reached, resets in 2h", NOW))
        self.assertIsNone(ug.parse_quota_banner("all good", NOW))
        self.assertIsNone(ug.parse_quota_banner("quota reached. Resets in 5h", NOW))  # no pool named

    def test_banner_blocks_the_pool_until_reset_and_other_pools_start_blind(self):
        with tempfile.TemporaryDirectory() as t:
            path = t + "/banner.json"
            self.assertEqual(ug.record_quota_banner(self.TEXT, NOW, path), "claude")
            with mock.patch.object(ug, "BANNER_FILE", path), \
                    mock.patch.object(ug, "antigravity_pools", return_value=None), \
                    mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                    mock.patch.object(ug.time, "time", return_value=NOW + 60):
                pools = ug.antigravity_reading()
                self.assertEqual(set(pools), {"claude"})
                row = ug.antigravity_result(pools, 95, NOW + 60, model="claude-sonnet-5-5-high")
                self.assertEqual((row["verdict"], row["blocked_until"]), ("blocked", NOW + 94 * 3600 + 29 * 60))
                self.assertEqual(ug.antigravity_result(pools, 95, NOW + 60, model="gemini-4-neon-low")["verdict"],
                                 "allowed")  # no reading for that pool: allowed, as in check
            with mock.patch.object(ug, "BANNER_FILE", path), \
                    mock.patch.object(ug, "antigravity_pools", return_value=None), \
                    mock.patch.object(ug.time, "time", return_value=NOW + 95 * 3600):
                self.assertIsNone(ug.antigravity_reading())

    def test_unlisted_model_id_is_not_eligible(self):
        pools = {"gemini-flash": {"pct": 2, "resets_at": FUT, "observed_at": NOW}}
        chain = [{"provider": "antigravity", "model": "mystery-model-high"}]
        with tempfile.TemporaryDirectory() as t, \
                mock.patch.dict(ug.READERS, {"antigravity": lambda: pools}), \
                mock.patch.object(ug, "antigravity_models", return_value={"gemini-4-neon-low"}), \
                mock.patch.object(ug, "live_workers", return_value=rows(0)), \
                mock.patch.object(ug.time, "time", return_value=NOW):
            with open(t + "/p.json", "w") as f:
                json.dump({"roles": {"dev": {"chain": chain}}}, f)
            with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": t + "/p.json"}):
                result = ug.pick("dev", None, None, 95, 1)
        self.assertIsNone(result["selected"])
        self.assertEqual(result["candidates"][0]["verdict"], "model not recognized")


class ProjectPresetsMergeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base_presets_path = os.path.join(self.tmp.name, "presets.json")
        with open(self.base_presets_path, "w") as f:
            json.dump({
                "default_chain": ["claude", "cursor", "antigravity"],
                "roles": {
                    "elon": {
                        "tier": "strong",
                        "chain": [
                            {"provider": "antigravity", "model": "gemini-4-neon-medium"},
                            {"provider": "claude", "model": "opus", "effort": "medium"},
                        ],
                    },
                    "fullstack-dev": {
                        "tier": "workhorse",
                        "chain": [
                            {"provider": "claude", "model": "sonnet", "effort": "medium"},
                            {"provider": "cursor", "model": "grok-4.7-high"},
                        ],
                        "pin": True,
                    },
                },
            }, f)

    def test_role_chain_and_pick_merge_project_presets_via_env_and_git_root(self):
        repo_dir = os.path.join(self.tmp.name, "project-a")
        subdir = os.path.join(repo_dir, "src", "nested")
        os.makedirs(subdir)
        os.makedirs(os.path.join(repo_dir, ".git"))
        os.makedirs(os.path.join(repo_dir, ".orca"))
        proj_presets_path = os.path.join(repo_dir, ".orca", "presets.project.json")
        with open(proj_presets_path, "w") as f:
            json.dump({
                "roles": {
                    "elon": {
                        "chain": [
                            {"provider": "claude", "model": "claude-opus-5-5", "effort": "high"},
                        ],
                        "pin": True,
                    },
                },
            }, f)

        # 1. Via USAGE_GATE_PROJECT_PRESETS env var
        with mock.patch.dict(os.environ, {
            "USAGE_GATE_PRESETS": self.base_presets_path,
            "USAGE_GATE_PROJECT_PRESETS": proj_presets_path,
        }):
            chain, pinned = ug.role_chain("elon")
            self.assertTrue(pinned)
            self.assertEqual(chain, [{"provider": "claude", "model": "claude-opus-5-5", "effort": "high"}])

        # 2. Via git repo root discovery from a nested directory
        old_cwd = os.getcwd()
        try:
            os.chdir(subdir)
            env = {"USAGE_GATE_PRESETS": self.base_presets_path}
            with mock.patch.dict(os.environ, env):
                os.environ.pop("USAGE_GATE_PROJECT_PRESETS", None)
                with mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 20,
                }), contextlib.redirect_stdout(io.StringIO()) as out, \
                        contextlib.redirect_stderr(io.StringIO()):
                    rc = ug.main(["pick", "--role", "elon"])
                self.assertEqual(rc, 0)
                self.assertEqual(out.getvalue().strip(), "--agent claude --model claude-opus-5-5 --effort high")
        finally:
            os.chdir(old_cwd)

    def test_non_canonical_project_role_in_pick_and_usage_gate_hook(self):
        import subprocess
        repo_dir = os.path.join(self.tmp.name, "project-b")
        os.makedirs(os.path.join(repo_dir, ".git"))
        os.makedirs(os.path.join(repo_dir, ".orca"))
        proj_presets_path = os.path.join(repo_dir, ".orca", "presets.project.json")
        with open(proj_presets_path, "w") as f:
            json.dump({
                "roles": {
                    "stream-health": {
                        "tier": "workhorse",
                        "chain": [
                            {"provider": "claude", "model": "sonnet", "effort": "medium"},
                            {"provider": "cursor", "model": "grok-4.7-high"},
                        ],
                    },
                },
            }, f)

        with mock.patch.dict(os.environ, {
            "USAGE_GATE_PRESETS": self.base_presets_path,
            "USAGE_GATE_PROJECT_PRESETS": proj_presets_path,
        }), mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
            "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10 if p == "claude" else 80,
        }), contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            rc = ug.main(["pick", "--role", "stream-health"])
            self.assertEqual(rc, 0)
            self.assertEqual(out.getvalue().strip(), "--agent claude --model sonnet --effort medium")

        # Verify usage-gate-hook.py recognizes stream-health via git repo root discovery
        state_dir = os.path.join(self.tmp.name, "state")
        os.makedirs(state_dir)
        now = ug.time.time() if hasattr(ug.time.time, "__call__") else 1_000_000_000.0
        import time as real_time
        now = real_time.time()
        fut = now + 3 * 86400
        with open(os.path.join(state_dir, "claude-rate-limits.json"), "w") as f:
            json.dump({"seven_day": {"used_percentage": 20.0, "resets_at": fut}, "_written_at": now}, f)
        summary_path = os.path.join(state_dir, "cursor-summary.json")
        ends = ug.datetime.fromtimestamp(fut, timezone.utc).isoformat()
        with open(summary_path, "w") as f:
            json.dump({
                "billingCycleStart": "2026-09-25T00:00:00+00:00",
                "billingCycleEnd": ends,
                "individualUsage": {"plan": {"enabled": True, "totalPercentUsed": 80, "autoPercentUsed": 80}},
            }, f)
        hook_path = os.path.join(os.path.dirname(__file__), "..", "usage-gate-hook.py")
        env = dict(
            os.environ,
            HOME=self.tmp.name,
            USAGE_GATE_STATE=state_dir,
            USAGE_GATE_ORCA="false",
            USAGE_GATE_PRESETS=self.base_presets_path,
            USAGE_GATE_CURSOR_SUMMARY=summary_path,
            FLEET_WATCH_TEST_LOAD_PER_CORE="0.20",
            FLEET_WATCH_TEST_FREE_GB="12.0",
        )
        env.pop("USAGE_GATE_PROJECT_PRESETS", None)
        proc = subprocess.run(
            [sys.executable, hook_path],
            input=json.dumps({
                "tool_name": "Bash",
                "tool_input": {
                    "command": "orca orchestration worker-start --task t --agent cursor --model grok-4.7-high --task-title 'stream-health - check'",
                },
            }),
            capture_output=True, text=True, env=env, cwd=repo_dir, timeout=15,
        )
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(proc.stdout.strip(), "")
        self.assertNotIn("no known role prefix", proc.stderr)
        self.assertIn("Usage gate pick recommends claude for stream-health", proc.stderr)

    def test_usage_gate_hook_enforces_coordinator_load_and_memory_hard_gate(self):
        import subprocess, time as real_time
        state_dir = os.path.join(self.tmp.name, "state-overflow")
        os.makedirs(state_dir)
        now = real_time.time()
        with open(os.path.join(state_dir, "claude-rate-limits.json"), "w") as f:
            json.dump({"seven_day": {"used_percentage": 15.0, "resets_at": now + 86400}, "_written_at": now}, f)
        fw_cfg_path = os.path.join(self.tmp.name, "fleet-watch.json")
        with open(fw_cfg_path, "w") as f:
            json.dump({"host_caps": {"local": 4, "overflow-1": 2, "overflow-2": 2}}, f)
        hook_path = os.path.join(os.path.dirname(__file__), "..", "usage-gate-hook.py")
        env = dict(
            os.environ,
            HOME=self.tmp.name,
            USAGE_GATE_STATE=state_dir,
            USAGE_GATE_ORCA="false",
            USAGE_GATE_PRESETS=self.base_presets_path,
            FLEET_WATCH_CONFIG=fw_cfg_path,
            FLEET_WATCH_TEST_LOAD_PER_CORE="0.85",
            FLEET_WATCH_TEST_FREE_GB="12.0",
        )
        env.pop("ORCA_WORKSPACE_ID", None)
        env.pop("ORCA_WORKTREE_ID", None)
        proc = subprocess.run(
            [sys.executable, hook_path],
            input=json.dumps({
                "tool_name": "Bash",
                "tool_input": {"command": "orca orchestration worker-start --task t --agent claude --spec ok"},
            }),
            capture_output=True, text=True, env=env, timeout=15,
        )
        self.assertEqual(proc.returncode, 0)
        output = json.loads(proc.stdout)["hookSpecificOutput"]
        self.assertEqual(output["permissionDecision"], "deny")
        self.assertIn("overflow-1", output["permissionDecisionReason"])
        self.assertIn("script/start-remote-worker.sh --on overflow-1", output["permissionDecisionReason"])


class BuilderCursorRoute(unittest.TestCase):
    """Owner 2026-12-11 (#2439): builders walk Claude, then Antigravity, never Grok without --bounded.

    The preset text may list them in any order. Strong roles other than qa-sdet never take Grok or Cursor.
    Light is whatever role pick already stores as tier light (fullstack-dev-small).
    """

    PRESETS = os.path.join(os.path.dirname(__file__), "..", "..", ".orca", "presets.json")
    FS = [{"provider": "claude", "model": "sonnet", "effort": "medium"},
          {"provider": "antigravity", "model": "gemini-4-neon-medium"},
          {"provider": "cursor", "model": "grok-4.7-high"}]
    LIGHT = [{"provider": "claude", "model": "haiku"},
             {"provider": "antigravity", "model": "gemini-3.8-flash"},
             {"provider": "cursor", "model": "grok-4.7-high"}]

    def flags(self, role, roles, weekly, extra=()):
        path = os.path.join(self.tmp, "presets.json")
        with open(path, "w") as handle:
            json.dump({"roles": roles}, handle)

        def fake_run(provider, *_args, **_kwargs):
            used = weekly.get(provider, 10)
            verdict = weekly.get(provider + ":verdict")
            if verdict is None:
                verdict = "blocked" if used >= 95 else "allowed"
            return {"provider": provider, "verdict": verdict, "ceiling": 95,
                    "weekly_used": used, "reserve": 0}

        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            status = ug.main(["pick", "--role", role, *extra])
        return status, out.getvalue().strip()

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, ignore_errors=True))

    def test_builder_names_are_fullstack_dev_and_light_tier(self):
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}):
            self.assertTrue(ug.is_builder_role("fullstack-dev"))
            self.assertTrue(ug.is_builder_role("fullstack-dev-small"))
            for role in ("elon", "architect-pm", "qa-sdet", "secops-finops", "release-manager"):
                self.assertFalse(ug.is_builder_role(role), role)

    GROK = "--agent grok --model grok-4.7"

    def test_fullstack_dev_picks_antigravity_even_if_text_lists_claude_or_cursor_first(self):
        chain = [self.FS[2], self.FS[0], self.FS[1]]
        roles = {"fullstack-dev": {"tier": "workhorse", "pin": True, "chain": chain}}
        status, out = self.flags("fullstack-dev", roles, {"cursor": 5, "claude": 40, "antigravity": 5})
        self.assertEqual((status, out), (0, "--agent antigravity --model gemini-4-neon-medium"))

    def test_sensitive_unit_picks_antigravity_first_then_claude_and_never_grok(self):
        roles = {"fullstack-dev": {"tier": "workhorse", "pin": True, "chain": self.FS}}
        status, out = self.flags("fullstack-dev", roles, {"claude": 40, "antigravity": 5}, extra=("--sensitive",))
        self.assertEqual((status, out), (0, "--agent antigravity --model gemini-4-neon-medium"))
        status, out = self.flags("fullstack-dev", roles, {"claude": 40, "antigravity": 96}, extra=("--sensitive",))
        self.assertEqual((status, out), (0, "--agent claude --model sonnet --effort medium"))
        status, out = self.flags("fullstack-dev", roles, {"claude": 96, "antigravity": 96}, extra=("--sensitive",))
        self.assertEqual((status, out), (3, ""))

    def test_fullstack_dev_skips_grok_when_the_chain_omits_it(self):
        chain = [entry for entry in self.FS if entry["provider"] != "cursor"]
        roles = {"fullstack-dev": {"tier": "workhorse", "pin": True, "chain": chain}}
        status, out = self.flags("fullstack-dev", roles, {"claude": 96, "antigravity": 10})
        self.assertEqual((status, out), (0, "--agent antigravity --model gemini-4-neon-medium"))

    def test_fullstack_dev_picks_antigravity_while_claude_and_grok_are_allowed(self):
        # Owner 2026-12-27 (#3106): builders walk Antigravity Gemini first, even while Claude has headroom.
        roles = {"fullstack-dev": {"tier": "workhorse", "pin": True, "chain": self.FS}}
        status, out = self.flags("fullstack-dev", roles, {"claude": 40, "antigravity": 5})
        self.assertEqual((status, out), (0, "--agent antigravity --model gemini-4-neon-medium"))

    def test_fullstack_dev_falls_to_claude_not_grok_when_antigravity_is_blocked(self):
        roles = {"fullstack-dev": {"tier": "workhorse", "pin": True, "chain": self.FS}}
        status, out = self.flags("fullstack-dev", roles, {"claude": 40, "antigravity": 96, "cursor": 5})
        self.assertEqual((status, out), (0, "--agent claude --model sonnet --effort medium"))

    def test_grok_is_omitted_for_broad_bounded_and_sensitive_fullstack_dev(self):
        # owner 2026-12-26 (#3055): Grok is omitted from automatic pick chains; all blocked exits 3
        roles = {"fullstack-dev": {"tier": "workhorse", "pin": True, "chain": self.FS}}
        blocked = {"claude": 96, "antigravity": 96, "cursor": 5}
        for extra in ((), ("--bounded",), ("--sensitive",)):
            with self.subTest(extra=extra):
                self.assertEqual(self.flags("fullstack-dev", roles, blocked, extra=extra), (3, ""))

    def test_light_tier_picks_antigravity_then_claude_never_grok(self):
        roles = {"clerk": {"tier": "light", "chain": self.LIGHT},
                 "fullstack-dev-small": {"tier": "light", "chain": self.LIGHT}}
        status, out = self.flags("clerk", roles, {"claude": 40, "antigravity": 1})
        self.assertEqual((status, out), (0, "--agent antigravity --model gemini-3.8-flash"))
        status, out = self.flags("clerk", roles, {"claude": 40, "antigravity": 96}, extra=("--sensitive",))
        self.assertEqual((status, out), (0, "--agent claude --model haiku"))
        status, out = self.flags("fullstack-dev-small", roles, {"claude": 96, "antigravity": 5})
        self.assertEqual((status, out), (0, "--agent antigravity --model gemini-3.8-flash"))
        status, out = self.flags("fullstack-dev-small", roles, {"claude": 96, "antigravity": 96, "cursor": 5})
        self.assertEqual((status, out), (3, ""))

    def test_shipped_builders_pick_antigravity_and_fall_back_to_claude(self):
        with open(self.PRESETS) as handle:
            roles = json.load(handle)["roles"]
        for role, claude, antigravity, last in (
                ("fullstack-dev", "--agent claude --model opus --effort medium",
                 "--agent antigravity --model gemini-helium-high", (4, "")),  # Grok omitted (#3055)
                # Exit 4, not 3: Antigravity has quota, the flag is what rules it out.
                ("fullstack-dev-small", "--agent claude --model haiku",
                 "--agent antigravity --model gemini-helium-high", (4, ""))):
            with self.subTest(role=role):
                self.assertEqual(self.flags(role, roles, {}), (0, antigravity))
                self.assertEqual(self.flags(role, roles, {"antigravity": 96}), (0, claude))
                self.assertEqual(self.flags(role, roles, {}, extra=("--avoid-provider", "antigravity")), (0, claude))
                self.assertEqual(self.flags(role, roles, {"claude": 96}, extra=("--avoid-provider", "antigravity")), last)

    def test_shipped_elon_still_picks_antigravity_first(self):
        with open(self.PRESETS) as handle:
            roles = json.load(handle)["roles"]
        self.assertEqual(self.flags("elon", roles, {}), (0, "--agent antigravity --model gemini-4-neon-high"))
        self.assertEqual(self.flags("elon", roles, {"antigravity": 96}),
                         (0, "--agent claude --model fable --effort medium"))

    def test_no_role_ever_gets_cursor_flags_and_all_blocked_reports_a_queue(self):
        with open(self.PRESETS) as handle:
            roles = json.load(handle)["roles"]
        stuck = {"grok:verdict": "blocked", "claude": 96, "antigravity": 96, "cursor": 1}
        for role in roles:
            for weekly in ({"claude": 96, "antigravity": 96, "cursor": 1}, stuck, {"cursor": 1}):
                with self.subTest(role=role, weekly=weekly):
                    status, out = self.flags(role, roles, weekly)
                    self.assertNotIn("cursor", out)
            status, out = self.flags(role, roles, stuck)
            self.assertEqual(out, "", role)
            self.assertIn(status, (3, 4))
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "blocked", "ceiling": 95, "weekly_used": 96, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            result = ug.pick("fullstack-dev", None, None, None, None)
        self.assertEqual((result["selected"], result["queue"]), (None, True))

    def test_strong_roles_never_pick_grok(self):
        chain = [{"provider": "grok", "model": "grok-4.7"},
                 {"provider": "claude", "model": "opus", "effort": "medium"},
                 {"provider": "antigravity", "model": "gemini-4-neon-high"}]
        roles = {role: {"tier": "strong", "chain": chain}
                 for role in ("elon", "architect-pm", "secops-finops")}
        for role, expected in (("elon", "--agent claude --model opus --effort medium"),
                               ("architect-pm", "--agent antigravity --model gemini-4-neon-high"),
                               ("secops-finops", "--agent claude --model opus --effort medium")):
            with self.subTest(role=role):
                status, out = self.flags(role, roles, {"claude": 40, "antigravity": 40})
                self.assertEqual((status, out), (0, expected))
                self.assertNotIn("grok", out)

    def test_qa_sdet_picks_claude_first_and_omits_grok(self):
        chain = [{"provider": "claude", "model": "opus", "effort": "medium"},
                 {"provider": "antigravity", "model": "gemini-4-neon-high"},
                 {"provider": "cursor", "model": "grok-4.7-high"}]
        roles = {"qa-sdet": {"tier": "strong", "chain": chain}}
        status, out = self.flags("qa-sdet", roles, {"claude": 40, "antigravity": 5})
        self.assertEqual((status, out), (0, "--agent claude --model opus --effort medium"))
        status, out = self.flags("qa-sdet", roles, {"claude": 96, "antigravity": 5})
        self.assertEqual((status, out), (0, "--agent antigravity --model gemini-4-neon-high"))
        status, out = self.flags("qa-sdet", roles, {"claude": 96, "antigravity": 96})
        self.assertEqual((status, out), (3, ""))
        path = os.path.join(self.tmp, "presets.json")
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            picked = ug.pick("qa-sdet", "grok", None, None, None)["selected"]
        self.assertEqual(picked["provider"], "claude")
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            picked = ug.pick("qa-sdet", "claude", None, None, None)["selected"]
        self.assertEqual((picked["provider"], picked["model"]), ("antigravity", "gemini-4-neon-high"))

    def test_a_cursor_entry_in_a_chain_is_never_picked(self):
        chain = [{"provider": "cursor", "model": "grok-4.7-high"},
                 {"provider": "claude", "model": "opus", "effort": "medium"},
                 {"provider": "antigravity", "model": "gemini-4-neon-high"}]
        roles = {"qa-sdet": {"tier": "strong", "chain": chain}}
        status, out = self.flags("qa-sdet", roles, {"grok:verdict": "blocked", "cursor": 1, "claude": 96, "antigravity": 96})
        self.assertEqual((status, out), (3, ""))

    def test_qa_sdet_falls_back_to_a_different_claude_model_when_other_families_are_blocked(self):
        chain = [{"provider": "claude", "model": "fable", "effort": "high"},
                 {"provider": "claude", "model": "opus", "effort": "high"},
                 {"provider": "antigravity", "model": "gemini-4-neon-high"},
                 {"provider": "cursor", "model": "grok-4.7-high"}]
        path = os.path.join(self.tmp, "fallback.json")
        with open(path, "w") as handle:
            json.dump({"roles": {"qa-sdet": {"tier": "strong", "chain": chain}}}, handle)

        def fake_run(provider, *_args, **_kwargs):
            blocked = provider != "claude"
            return {"provider": provider, "verdict": "blocked" if blocked else "allowed",
                    "ceiling": 95, "weekly_used": 96 if blocked else 10, "reserve": 0,
                    "blocked_until": FUT if blocked else None}

        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            result = ug.pick("qa-sdet", "claude", None, None, None)
        self.assertEqual(result["selected"]["provider"], "claude")
        self.assertEqual(result["selected"]["model"], "opus")
        self.assertTrue(result["selected"].get("same_family_fallback"))
        models = [row["model"] for row in result["candidates"] if row.get("same_family_fallback")]
        self.assertEqual(models, ["opus", "fable", "sonnet"])

    def test_shipped_chains_match_the_builder_rule(self):
        with open(self.PRESETS) as handle:
            presets = json.load(handle)
        roles = presets["roles"]
        self.assertEqual(presets["default_chain"], ["antigravity", "claude"])
        fullstack = roles["fullstack-dev"]["chain"]
        # owner 2026-12-27 (#3106), 2026-12-26 (#3055): Gemini first, Claude fallback, never Grok
        self.assertEqual([(entry["provider"], entry["model"]) for entry in fullstack],
                         [("antigravity", "gemini-helium-high"), ("claude", "opus")])
        self.assertEqual(roles["fullstack-dev-sensitive"]["chain"],
                         [{"provider": "antigravity", "model": "gemini-4-neon-high"},
                          {"provider": "claude", "model": "opus", "effort": "high"}])
        self.assertEqual(roles["architect-pm"]["chain"],
                         [{"provider": "antigravity", "model": "gemini-4-neon-high"},
                          {"provider": "claude", "model": "opus", "effort": "high"}])
        for role in ("secops-finops", "fullstack-dev-strong"):
            models = [entry["model"] for entry in roles[role]["chain"] if entry["provider"] == "claude"]
            self.assertEqual(models, ["fable", "opus"], role)
        for role in ("qa-sdet", "reviewer_strong"):
            models = [entry["model"] for entry in roles[role]["chain"] if entry["provider"] == "claude"]
            self.assertEqual(models, ["opus", "fable"], role)  # owner 2026-12-29 (#3216): Opus ahead of Fable
            self.assertEqual([entry["provider"] for entry in roles[role]["chain"]],
                             ["claude", "claude", "antigravity"], role)
        light = roles["fullstack-dev-small"]
        self.assertEqual(light["tier"], "light")
        self.assertEqual([entry["provider"] for entry in light["chain"]], ["antigravity", "claude"])
        everywhere = {entry["provider"] for role in roles.values() for entry in role.get("chain", [])}
        self.assertNotIn("cursor", everywhere)
        self.assertNotIn("grok", everywhere)
        # owner 2026-12-12 (#2499): the coordinator starts on Antigravity Neon high, then Claude Fable medium, then Opus
        self.assertEqual(roles["elon"]["chain"], [{"provider": "antigravity", "model": "gemini-4-neon-high"},
                                                  {"provider": "claude", "model": "fable", "effort": "medium"},
                                                  {"provider": "claude", "model": "opus", "effort": "medium"}])


class StrongTierPick(unittest.TestCase):
    """dotfiles #1396 + #3106: --tier strong walks Gemini Neon high first, then Claude Fable, Opus, never Grok."""

    PRESETS = BuilderCursorRoute.PRESETS
    FABLE = "--agent claude --model fable --effort high"
    OPUS = "--agent claude --model opus --effort high"
    HELIUM = "--agent antigravity --model gemini-helium-high"
    NEON = "--agent antigravity --model gemini-4-neon-high"

    def medium(self, weekly, extra=()):
        return self.flags("fullstack-dev", weekly, extra=("--tier", "medium", *extra))

    def test_size_m_picks_helium_then_opus_then_sonnet_and_size_l_picks_neon(self):
        self.assertEqual(self.medium({}), (0, self.HELIUM))
        self.assertEqual(self.medium({"antigravity": 96}), (0, "--agent claude --model opus --effort medium"))
        self.assertEqual(self.medium({"antigravity": 96}, ("--skip-model", "opus")),
                         (0, "--agent claude --model sonnet --effort medium"))
        self.assertEqual(self.flags("fullstack-dev", {}), (0, self.NEON))  # size:L picks Gemini Neon high first
        self.assertEqual(self.flags("fullstack-dev", {"antigravity": 96}), (0, self.FABLE))
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            self.assertEqual(ug.pick("fullstack-dev", None, None, None, None)["selected"]["model"], "gemini-helium-high")

    def flags(self, role, weekly, extra=()):
        def fake_run(provider, *_args, **_kwargs):
            used = weekly.get(provider, 10)
            return {"provider": provider, "verdict": "blocked" if used >= 95 else "allowed",
                    "ceiling": 95, "weekly_used": used, "reserve": 0}

        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            status = ug.main(["pick", "--role", role, *(extra if "--tier" in extra else ("--tier", "strong", *extra))])
        return status, out.getvalue().strip()

    def test_strong_tier_picks_neon_then_fable_then_opus_and_never_grok(self):
        for role in ("fullstack-dev", "release-manager", "fullstack-dev-strong"):
            with self.subTest(role=role):
                self.assertEqual(self.flags(role, {}), (0, self.NEON))
                self.assertEqual(self.flags(role, {"antigravity": 96}), (0, self.FABLE))
                self.assertEqual(self.flags(role, {"antigravity": 96}, extra=("--skip-model", "fable")), (0, self.OPUS))
                self.assertEqual(self.flags(role, {"claude": 96, "antigravity": 96}), (3, ""))

    def test_strong_builder_role_without_the_flag_never_picks_grok(self):
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "blocked" if p != "grok" else "allowed",
                    "ceiling": 95, "weekly_used": 96, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            result = ug.pick("fullstack-dev-strong", None, None, None, None)
        self.assertIsNone(result["selected"])
        self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_fullstack_dev_strong_is_a_builder_role(self):
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}):
            self.assertTrue(ug.is_builder_role("fullstack-dev-strong"))

    def test_without_the_flag_simple_tasks_keep_their_tier(self):
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None):
            picked = {role: ug.pick(role, None, None, None, None)["selected"]["model"]
                      for role in ("fullstack-dev", "fullstack-dev-medium", "release-manager", "support-csm",
                                   "light", "fullstack-dev-small")}
        self.assertEqual(picked, {"fullstack-dev": "gemini-helium-high",
                                  "fullstack-dev-medium": "gemini-helium-high",
                                  "release-manager": "gemini-helium-high",
                                  "support-csm": "gemini-4-neon-high",
                                  "light": "gemini-helium-high",
                                  "fullstack-dev-small": "gemini-helium-high"})


class ClaudeModelCompare2499(unittest.TestCase):
    """#2499 Fix round 1: avoid and skip compare Claude models by name, so a full id counts as its short name.

    Shipped presets, every other family blocked, Claude allowed (tests 1 to 4); nothing blocked for test 5.
    """

    PRESETS = BuilderCursorRoute.PRESETS

    def flags(self, *args, others_blocked=True):
        def fake_run(provider, *_args, **_kwargs):
            blocked = others_blocked and provider != "claude"
            return {"provider": provider, "verdict": "blocked" if blocked else "allowed", "ceiling": 95,
                    "weekly_used": 96 if blocked else 10, "reserve": 0, "blocked_until": FUT if blocked else None}

        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            status = ug.main(["pick", *args])
        return status, out.getvalue().strip()

    def verifier(self, role, avoid_model, skip_model=None):
        return self.flags("--role", role, "--avoid-family", "claude", "--avoid-model", avoid_model,
                          *(("--skip-model", skip_model) if skip_model else ()))

    def test_1_a_skipped_fable_is_not_offered_again_by_the_same_family_fallback(self):
        self.assertEqual(self.verifier("reviewer", "sonnet", "fable"), (0, "--agent claude --model opus --effort high"))

    def test_2_a_skipped_fable_and_an_opus_builder_leave_sonnet(self):
        self.assertEqual(self.verifier("qa-sdet", "opus", "fable"), (0, "--agent claude --model sonnet --effort medium"))

    def test_3_skipping_the_only_claude_entry_of_the_chain_still_offers_the_others(self):
        self.assertEqual(self.verifier("reviewer", "fable", "sonnet"), (0, "--agent claude --model opus --effort high"))

    def test_4_a_full_fable_id_is_the_fable_builder(self):
        for builder in ("claude-fable-5-2", "claude-fable-5-2-high"):
            with self.subTest(builder=builder):
                self.assertEqual(self.verifier("qa-sdet", builder), (0, "--agent claude --model opus --effort high"))

    def test_5_a_full_id_skip_drops_the_chain_entry(self):
        self.assertEqual(self.flags("--role", "fullstack-dev", "--tier", "strong", "--skip-model", "claude-fable-5-2",
                                    "--avoid-provider", "antigravity", others_blocked=False),
                         (0, "--agent claude --model opus --effort high"))
        self.assertEqual(self.flags("--role", "fullstack-dev", "--tier", "medium", "--skip-model", "claude-opus-5-5",
                                    "--avoid-provider", "antigravity", others_blocked=False),
                         (0, "--agent claude --model sonnet --effort medium"))


class GrokGate(unittest.TestCase):
    """dotfiles #1097: Grok has no usage API, so its gate is a live worker count per host (2 since #2539)."""

    def verdict(self, live):
        with mock.patch.object(ug, "live_workers", return_value=live):
            return ug.run("grok", None, None)

    def test_allowed_with_no_live_grok_worker(self):
        self.assertEqual(self.verdict([])["verdict"], "allowed")

    def test_allowed_at_one_and_blocked_at_two_live_grok_workers(self):
        self.assertEqual(self.verdict([{"agent": "grok"}])["verdict"], "allowed")
        row = self.verdict([{"agent": "grok"}] * 2)
        self.assertEqual(row["verdict"], "blocked")
        self.assertIn("2 live grok workers per host", row["reason"])

    def test_unknown_when_orca_cannot_say(self):
        self.assertEqual(self.verdict(None)["verdict"], "unknown")

    def test_live_count_asks_orca_for_grok_workers(self):
        with mock.patch.object(ug, "live_workers", return_value=[]) as live:
            ug.run("grok", None, None)
        live.assert_called_with("grok")

    def test_check_exit_codes(self):
        for live, code in (([], 0), ([{"agent": "grok"}], 0), ([{"agent": "grok"}] * 2, 3), (None, 4)):
            with self.subTest(code=code), mock.patch.object(ug, "live_workers", return_value=live), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(ug.main(["check", "--provider", "grok"]), code)

    def test_skip_model_reaches_the_same_family_fallback(self):
        chain = [{"provider": "claude", "model": "fable", "effort": "high"},
                 {"provider": "claude", "model": "opus", "effort": "high"},
                 {"provider": "claude", "model": "sonnet", "effort": "medium"},
                 {"provider": "antigravity", "model": "gemini-4-neon-high"}]
        handle = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
        self.addCleanup(os.unlink, handle.name)
        json.dump({"roles": {"qa-sdet": {"tier": "strong", "chain": chain}}}, handle)
        handle.close()
        path = handle.name

        def fake_run(provider, *_args, **_kwargs):
            blocked = provider != "claude"
            return {"provider": provider, "verdict": "blocked" if blocked else "allowed",
                    "ceiling": 95, "weekly_used": 96 if blocked else 10, "reserve": 0, "blocked_until": FUT if blocked else None}

        for avoid, skip, expected in (("sonnet", "fable", "opus"), ("fable", "sonnet", "opus"), ("opus", "fable", "sonnet")):
            with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path}), \
                    mock.patch.object(ug, "run", side_effect=fake_run), \
                    mock.patch.object(ug, "antigravity_models", return_value=None):
                result = ug.pick("qa-sdet", "claude", None, None, None, avoid_model=avoid, skip_model=skip)
            self.assertEqual(result["selected"]["model"], expected, (avoid, skip))

    def test_fable_is_claude_family(self):
        for provider in ("claude", "ungated"):
            self.assertEqual(ug.family({"provider": provider, "model": "fable"}), "claude")
        self.assertEqual(ug.family({"provider": "other", "model": "claude-fable-5-2"}), "claude")
        self.assertEqual(ug.model_family("agy", "fable"), "claude")

    def test_grok_family(self):
        self.assertEqual(ug.family({"provider": "grok", "model": "grok-4.7"}), "grok")
        self.assertEqual(ug.model_family("grok", "grok-4.7"), "grok")

    def test_avoid_provider_accepts_grok(self):
        with mock.patch.object(ug, "pick", return_value={"selected": None, "candidates": [], "blocked_until_local": "x"}) as pick, \
                contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            ug.main(["pick", "--role", "fullstack-dev", "--avoid-provider", "grok"])
        self.assertEqual(pick.call_args.args[5], "grok")

    def test_routing_doc_names_grok_lane(self):
        path = os.path.join(os.path.dirname(__file__), "..", "..", "templates", "agent-team", ".claude", "model-routing.md")
        with open(path) as handle:
            text = handle.read()
        self.assertNotIn("grok replaces cursor", text)
        self.assertIn("`--agent grok --model grok-4.7`", text)
        self.assertIn("grok_hosts", text)


class Pauses(unittest.TestCase):
    """A provider paused until a date is blocked for check and pick; an expired pause is ignored (#1115)."""
    PRESETS = os.path.join(os.path.dirname(__file__), "..", "..", ".orca", "presets.json")

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.today = ug.datetime.fromtimestamp(NOW).strftime("%Y-%m-%d")

    def configure(self, until=None, provider="grok", match_family=None, pauses=None):
        path = os.path.join(self.tmp, "config.json")
        config = ug.load_config()
        if pauses is not None:
            config["pauses"] = pauses
        else:
            entry = {"provider": provider, "until": until, "reason": "owner rule"}
            if match_family is not None:
                entry["match_family"] = match_family
            config["pauses"] = [entry]
        with open(path, "w") as f:
            json.dump(config, f)
        return mock.patch.multiple(ug, CONFIG=path, active_pause=real_active_pause)

    def check(self, provider, model=None, now=NOW, readers=None):
        argv = ["check", "--provider", provider] + (["--model", model] if model else [])
        with mock.patch.object(ug, "STATE", self.tmp), \
                mock.patch.dict(ug.READERS, readers or {}), \
                mock.patch.object(ug.time, "time", return_value=now), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            return ug.main(argv), json.loads(out.getvalue())

    def pick(self, role, avoid=None, now=NOW, grok_live=0):
        reading = {"pct": 10, "resets_at": now + 86400, "observed_at": now}
        agy = {"gemini-pro": reading, "gemini-flash": reading, "claude": reading}
        with mock.patch.object(ug, "STATE", self.tmp), \
                mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS}), \
                mock.patch.dict(ug.READERS, {"claude": lambda: reading, "cursor": lambda: reading,
                                             "antigravity": lambda: agy}), \
                mock.patch.object(ug, "live_workers",
                                  side_effect=lambda p, *a: rows(grok_live) if p == "grok" else []), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=now):
            return ug.pick(role, avoid, None, None, None)

    def test_a_paused_grok_is_blocked_with_the_reason_and_end_date(self):
        with self.configure("2026-12-31"):
            status, row = self.check("grok")
        self.assertEqual((status, row["verdict"]), (3, "blocked"))
        self.assertIn("paused until 2026-12-31", row["reason"])
        self.assertIn("owner rule", row["reason"])

    def test_the_grok_pause_also_blocks_cursor_grok_models(self):
        with self.configure("2026-12-31", match_family=True):
            status, row = self.check("cursor", "grok-4.7-high")
        self.assertEqual((status, row["verdict"]), (3, "blocked"))
        with self.configure("2026-12-31"):
            self.assertIsNone(ug.active_pause("cursor", "grok-4.7-high", NOW))

    def test_the_grok_pause_leaves_claude_alone(self):
        with self.configure("2026-12-31"):
            row = ug.run("claude", None, None, now=NOW, model="sonnet")
        self.assertNotIn("paused", row.get("reason", ""))

    def test_an_expired_pause_is_ignored(self):
        with self.configure("2000-01-01"):
            status, row = self.check("grok")
        self.assertEqual((status, row["verdict"]), (0, "allowed"))

    def test_the_pause_ends_on_its_until_date(self):
        with self.configure(self.today):
            self.assertEqual(self.check("grok")[0], 0)

    def test_pick_never_returns_grok_while_paused(self):
        for role, avoid in (("fullstack-dev", None), ("qa-sdet", "claude"), ("reviewer", None)):
            with self.subTest(role=role), self.configure("2026-12-31"):
                chosen = self.pick(role, avoid)["selected"]
                self.assertIsNotNone(chosen)
                self.assertNotEqual(ug.family(chosen), "grok")

    def test_grok_check_is_allowed_again_after_pause_while_pick_still_omits_grok(self):
        with self.configure("2000-01-01"):
            status, row = self.check("grok")
            result = self.pick("qa-sdet", "claude")
        self.assertEqual((status, row["verdict"]), (0, "allowed"))
        self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_the_committed_config_pauses_grok_until_owner_reenables(self):
        with mock.patch.object(ug, "CONFIG", os.path.join(os.path.dirname(ug.__file__), "usage-gate.config.json")), \
                mock.patch.object(ug, "active_pause", real_active_pause):
            pauses = ug.load_config()["pauses"]
            self.assertTrue(any(p.get("provider") == "grok" and "#3055" in p.get("reason", "") for p in pauses))
            status, row = self.check("grok", now=ug.datetime(2026, 12, 26, 12, 0).timestamp())
            self.assertEqual((status, row["verdict"]), (3, "blocked"))
            self.assertIn("paused until", row["reason"])

    def test_direct_claude_pause_blocks_claude_and_routes_builder_to_antigravity(self):
        during = ug.datetime(2026, 12, 20, 12, 0).timestamp()
        reading = {"pct": 10, "resets_at": during + 86400, "observed_at": during}
        agy = {"gemini-pro": reading, "gemini-flash": reading, "claude": reading}
        readers = {"claude": lambda: reading, "antigravity": lambda: agy}
        with self.configure("2026-12-21", provider="claude"):
            status, row = self.check("claude", now=during, readers=readers)
            self.assertEqual((status, row["verdict"]), (3, "blocked"))
            self.assertIn("paused until 2026-12-21", row["reason"])
            for model in ("gemini-helium-high", "claude-opus-5-5-high", "claude-sonnet-5-5-high"):
                with self.subTest(model=model):
                    agy_status, agy_row = self.check("antigravity", model=model, now=during, readers=readers)
                    self.assertEqual((agy_status, agy_row["verdict"]), (0, "allowed"))
            chosen = self.pick("fullstack-dev", now=during)["selected"]
        self.assertEqual((chosen["provider"], chosen["model"]), ("antigravity", "gemini-helium-high"))

    def test_direct_claude_pause_still_allows_antigravity_claude_verifier(self):
        during = ug.datetime(2026, 12, 20, 12, 0).timestamp()
        with self.configure("2026-12-21", provider="claude"):
            chosen = self.pick("qa-sdet", avoid="gemini", now=during, grok_live=2)["selected"]
        self.assertEqual((chosen["provider"], chosen["model"]), ("antigravity", "claude-opus-5-5-high"))

    def test_direct_claude_pause_auto_expires_on_until_date(self):
        after = ug.datetime(2026, 12, 21, 0, 0).timestamp()
        reading = {"pct": 10, "resets_at": after + 86400, "observed_at": after}
        with self.configure("2026-12-21", provider="claude"):
            status, row = self.check("claude", now=after, readers={"claude": lambda: reading})
            chosen = self.pick("fullstack-dev", now=after)["selected"]
            verifier = self.pick("qa-sdet", avoid="gemini", now=after)["selected"]
        self.assertEqual((status, row["verdict"]), (0, "allowed"))
        # Builder stays Gemini-first; verifier returns to direct Claude once the pause expires (#3106).
        self.assertEqual((chosen["provider"], chosen["model"]), ("antigravity", "gemini-helium-high"))
        self.assertEqual(verifier["provider"], "claude")

    def test_malformed_pauses_never_crash_and_valid_entries_still_apply(self):
        during = ug.datetime(2026, 12, 20, 12, 0).timestamp()
        reading = {"pct": 10, "resets_at": during + 86400, "observed_at": during}
        agy = {"gemini-pro": reading, "gemini-flash": reading, "claude": reading}
        readers = {"claude": lambda: reading, "antigravity": lambda: agy}
        for bad_pauses in ("not-a-list", None, {}):
            with self.subTest(bad_pauses=bad_pauses), self.configure(pauses=bad_pauses):
                status, row = self.check("claude", now=during, readers=readers)
                self.assertEqual((status, row["verdict"]), (0, "allowed"))
        mixed = [
            None,
            "claude",
            {},
            {"provider": "claude"},
            {"provider": 123, "until": "2026-12-21"},
            {"provider": "claude", "until": "not-a-date"},
            {"provider": "claude", "until": "2026-13-45"},
            {"provider": "claude", "until": "2026-1-1"},
            {"provider": "claude", "until": "2026-12-21", "match_family": "true"},
        ]
        with self.configure(pauses=mixed):
            agy_status, agy_row = self.check("antigravity", model="claude-opus-5-5-high", now=during, readers=readers)
            self.assertEqual((agy_status, agy_row["verdict"]), (0, "allowed"))
            claude_status, claude_row = self.check("claude", now=during, readers=readers)
            self.assertEqual((claude_status, claude_row["verdict"]), (3, "blocked"))


def setUpModule():
    """The verifier pick reads grok_hosts; keep this machine's fleet config out of the tests."""
    patcher = mock.patch.dict(os.environ, {"FLEET_PULL_CONFIG": "/nonexistent"})
    patcher.start()
    unittest.addModuleCleanup(patcher.stop)


class VerifierTable1305(unittest.TestCase):
    """One test per row of the verifier decision table (#1305, ADR 0003), through the real pick() and Grok gate.

    Mocked: the Claude and Antigravity readings and the live Grok worker count. Grok's row is the real
    grok_result(). grok_hosts is the fleet config key; None leaves it out.
    """

    PRESETS = os.path.join(os.path.dirname(__file__), "..", "..", ".orca", "presets.json")
    real_run = staticmethod(ug.run)

    def pick(self, role="qa-sdet", avoid="claude", claude=10, agy=10, grok_live=0, grok_hosts=None, host=None, builder_model=None):
        """claude and agy: weekly percent used, "blocked", or None (Antigravity unreadable). grok_live: live Grok workers."""
        def fake_run(provider, *args, **kwargs):
            if provider == "grok":
                return self.real_run(provider, *args, **kwargs)
            value = claude if provider == "claude" else agy
            if value is None:
                return {"provider": provider, "verdict": "allowed", "blind": True}
            blocked = value == "blocked"
            return {"provider": provider, "verdict": "blocked" if blocked else "allowed", "ceiling": 95,
                    "weekly_used": 96 if blocked else value, "reserve": 0,
                    "blocked_until": FUT if blocked else None}

        live = [{"agent": "grok"}] * grok_live
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        fleet = os.path.join(tmp, "config.json")
        with open(fleet, "w") as handle:
            json.dump({} if grok_hosts is None else {"grok_hosts": grok_hosts}, handle)
        env = {"USAGE_GATE_PRESETS": self.PRESETS, "FLEET_PULL_CONFIG": fleet}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=live), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
            status = ug.main(["pick", "--role", role, "--avoid-family", avoid, "--json",
                              *(["--host", host] if host else [])])
        return status, json.loads(out.getvalue())

    def chosen(self, result):
        selected = result["selected"]
        return selected["provider"] if selected else None

    # Row: claude builder. Owner 2026-12-26 (#3055): Gemini first, never Grok.
    def test_claude_builder_gets_antigravity_never_grok(self):
        for agy in (10, 80, None):
            with self.subTest(agy=agy):
                status, result = self.pick(agy=agy, grok_hosts=["Host-A"], host="host-a")
                self.assertEqual((status, self.chosen(result)), (0, "antigravity"))
                self.assertEqual(result["selected"]["model"], "gemini-4-neon-high")
                self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_claude_builder_with_two_live_grok_workers_gets_antigravity(self):
        status, result = self.pick(grok_live=2, grok_hosts=["host-a"], host="host-a")
        self.assertEqual((status, self.chosen(result)), (0, "antigravity"))
        self.assertEqual(result["selected"]["model"], "gemini-4-neon-high")

    def test_a_target_host_not_in_grok_hosts_gets_antigravity(self):
        for listed, host in ((["host-a"], "host-b"), ([], "host-a"), ([], None)):
            with self.subTest(listed=listed, host=host):
                status, result = self.pick(grok_hosts=listed, host=host)
                self.assertEqual((status, self.chosen(result)), (0, "antigravity"))

    def test_with_no_target_host_claude_builder_still_skips_grok(self):
        status, result = self.pick(agy="blocked", grok_hosts=["host-a"])
        self.assertEqual((status, self.chosen(result)), (0, "claude"))
        self.assertTrue(result["selected"]["same_family_fallback"])

    def test_claude_builder_antigravity_blocked_uses_same_family_not_grok(self):
        status, result = self.pick(agy="blocked")
        self.assertEqual((status, self.chosen(result)), (0, "claude"))
        self.assertTrue(result["selected"]["same_family_fallback"])
        self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_claude_builder_grok_blocked_picks_antigravity_even_with_little_left(self):
        status, result = self.pick(agy=90, grok_live=2)
        self.assertEqual((status, self.chosen(result)), (0, "antigravity"))

    def test_claude_builder_both_blocked_gets_a_different_claude_model(self):
        status, result = self.pick(agy="blocked", grok_live=2)
        selected = result["selected"]
        self.assertEqual((status, selected["provider"], selected["model"]), (0, "claude", "opus"))
        self.assertTrue(selected["same_family_fallback"])
        self.assertEqual([c["model"] for c in result["candidates"] if c.get("same_family_fallback")],
                         ["opus", "fable", "sonnet"])

    def test_claude_builder_a_lower_rank_is_not_a_fallback(self):
        status, result = self.pick(grok_live=2)
        self.assertFalse(result["selected"].get("same_family_fallback"))

    def test_the_cold_reviewer_has_the_same_order_and_omits_grok(self):
        status, result = self.pick(role="reviewer", grok_hosts=[])
        self.assertEqual((status, self.chosen(result)), (0, "antigravity"))
        self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])
        status, result = self.pick(role="reviewer", grok_live=2)
        self.assertEqual((status, self.chosen(result)), (0, "antigravity"))

    def test_grok_hosts_comes_from_the_pull_config_worker_startup_reads(self):
        with tempfile.TemporaryDirectory() as state:
            with open(os.path.join(state, "fleet-config.json"), "w") as handle:
                json.dump({"hosts": [], "grok_hosts": ["Host-A"]}, handle)
            with mock.patch.dict(os.environ, {"AGENT_STATE_DIR": state}):
                os.environ.pop("FLEET_PULL_CONFIG")
                self.assertEqual(ug.grok_hosts(), {"host-a"})
                with open(os.path.join(state, "fleet-pull.json"), "w") as handle:
                    json.dump({"grok_hosts": []}, handle)
                self.assertEqual(ug.grok_hosts(), set())

    # Row: Antigravity builder.
    def test_antigravity_builder_gets_claude_even_when_grok_is_idle(self):
        status, result = self.pick(avoid="gemini", claude=90, agy=10)
        self.assertEqual((status, self.chosen(result)), (0, "claude"))

    def test_antigravity_builder_gets_agy_claude_never_grok_when_claude_is_blocked(self):
        status, result = self.pick(avoid="gemini", claude="blocked")
        self.assertEqual((status, self.chosen(result), result["selected"]["model"]),
                         (0, "antigravity", "claude-opus-5-5-high"))
        self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_antigravity_builder_with_claude_and_grok_blocked_queues(self):
        status, result = self.pick(avoid="gemini", claude="blocked", agy="blocked", grok_live=2)
        self.assertEqual((status, result["queue"], result["selected"]), (3, True, None))

    def test_antigravity_builder_with_claude_and_grok_blocked_gets_antigravity_claude(self):
        for role in ("qa-sdet", "reviewer"):
            with self.subTest(role=role):
                status, result = self.pick(role=role, avoid="gemini", claude="blocked", grok_live=2)
                selected = result["selected"]
                self.assertEqual((status, selected["provider"], selected["model"], selected["cli_args"]),
                                 (0, "antigravity", "claude-opus-5-5-high", ["--model", "claude-opus-5-5-high"]))

    def test_antigravity_claude_is_never_offered_to_another_builder_family(self):
        for avoid in ("claude", "grok"):
            for claude, grok_live in ((10, 0), ("blocked", 2)):
                with self.subTest(avoid=avoid, claude=claude):
                    _, result = self.pick(avoid=avoid, claude=claude, grok_live=grok_live)
                    self.assertEqual([c for c in result["candidates"] if c["provider"] == "antigravity"
                                      and c["model"].startswith("claude-")], [])

    def test_claude_builder_with_every_pool_blocked_queues(self):
        status, result = self.pick(claude="blocked", agy="blocked", grok_live=2)
        self.assertEqual((status, result["queue"], result["selected"]), (3, True, None))

    # Row: Grok builder.
    def test_grok_builder_gets_claude(self):
        status, result = self.pick(avoid="grok")
        self.assertEqual((status, self.chosen(result)), (0, "claude"))

    def test_grok_builder_gets_antigravity_gemini_when_claude_is_blocked_and_never_gets_grok(self):
        status, result = self.pick(avoid="grok", claude="blocked", agy=10)
        self.assertEqual((status, self.chosen(result), result["selected"]["model"]),
                         (0, "antigravity", "gemini-4-neon-high"))
        self.assertEqual([c for c in result["candidates"] if c["provider"] == "antigravity"
                          and c["model"].startswith("claude-")], [])

    def test_grok_builder_queues_when_claude_and_antigravity_are_blocked_and_never_gets_grok(self):
        status, result = self.pick(avoid="grok", claude="blocked", agy="blocked")
        self.assertEqual((status, result["queue"], result["selected"]), (3, True, None))

    # Roles that never take Grok, with a Claude builder and Antigravity blocked.
    def test_never_grok_roles_queue_instead_of_taking_grok(self):
        for role in ug.STRONG_NO_GROK:
            with self.subTest(role=role):
                status, result = self.pick(role=role, agy="blocked")
                self.assertEqual((status, result["queue"], result["selected"]), (3, True, None))
                self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])


class TaskFit2372(unittest.TestCase):
    """#2372: --bounded and --no-ui through main(), the real Grok gate and the committed presets.

    Mocked: the Claude and Antigravity readings and the live Grok worker count.
    """

    GROK = ("grok", "grok-4.7")
    AGY = ("antigravity", "gemini-helium-high")
    CLAUDE = ("claude", "opus")

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def pick(self, role, *extra, claude="allowed", agy="allowed", grok_live=0, host="host-a",
             grok_hosts=("host-a",)):
        real_run = VerifierTable1305.real_run

        def fake_run(provider, *args, **kwargs):
            if provider == "grok":
                return real_run(provider, *args, **kwargs)
            verdict = claude if provider == "claude" else agy
            return {"provider": provider, "verdict": verdict, "ceiling": 95, "reserve": 0,
                    "weekly_used": 96 if verdict == "blocked" else 10}

        fleet = os.path.join(self.tmp, "fleet.json")
        with open(fleet, "w") as handle:
            json.dump({"grok_hosts": list(grok_hosts)}, handle)
        env = {"USAGE_GATE_PRESETS": BuilderCursorRoute.PRESETS, "FLEET_PULL_CONFIG": fleet,
               "USAGE_GATE_PROJECT_PRESETS": ""}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=[{"agent": "grok"}] * grok_live), \
                mock.patch.object(ug, "remote_host", return_value=None), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
            ug.main(["pick", "--role", role, "--json", "--host", host, *extra])
        return json.loads(out.getvalue())

    def chosen(self, *args, **kwargs):
        selected = self.pick(*args, **kwargs)["selected"]
        return (selected["provider"], selected["model"]) if selected else None

    def test_bounded_builder_omits_grok_and_picks_antigravity_then_claude(self):
        for role, claude in (("fullstack-dev", ("claude", "opus")),
                             ("fullstack-dev-small", ("claude", "haiku"))):
            with self.subTest(role=role):
                self.assertEqual(self.chosen(role, "--bounded"), self.AGY)
                self.assertEqual(self.chosen(role, "--bounded", agy="blocked"), claude)
                self.assertIsNone(self.chosen(role, "--bounded", claude="blocked", agy="blocked"))
                self.assertEqual([c["provider"] for c in self.pick(role, "--bounded")["candidates"]],
                                 ["antigravity", "claude"])
                self.assertEqual([c["provider"] for c in self.pick(role)["candidates"]],
                                 ["antigravity", "claude"])

    def test_bounded_falls_back_when_grok_is_full_or_the_host_is_not_listed(self):
        for case in ({"grok_live": 2}, {"grok_hosts": ("host-b",)}, {"grok_hosts": ()}):
            with self.subTest(case=case):
                self.assertEqual(self.chosen("fullstack-dev", "--bounded", **case), self.AGY)
                self.assertEqual(self.chosen("fullstack-dev", "--bounded", agy="blocked", **case), self.CLAUDE)
                self.assertIsNone(self.chosen("fullstack-dev", "--bounded", agy="blocked", claude="blocked", **case))

    def test_bounded_skips_a_paused_grok(self):
        path = os.path.join(self.tmp, "gate.json")
        config = ug.load_config()
        config["pauses"] = [{"provider": "grok", "until": "2999-01-01", "reason": "owner rule"}]
        with open(path, "w") as handle:
            json.dump(config, handle)
        real_run = VerifierTable1305.real_run

        def paused_run(provider, *args, **kwargs):
            if provider == "grok":
                return real_run(provider, *args, **kwargs)
            return {"provider": provider, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}

        with mock.patch.multiple(ug, CONFIG=path, active_pause=real_active_pause, run=paused_run,
                                 antigravity_models=lambda: None), \
                mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": BuilderCursorRoute.PRESETS}):
            result = ug.pick("fullstack-dev", None, None, None, None, bounded=True)
        self.assertEqual((result["selected"]["provider"], result["selected"]["model"]), self.AGY)

    def test_sensitive_and_strong_units_ignore_bounded(self):
        for extra in (("--sensitive",), ("--tier", "strong")):
            with self.subTest(extra=extra):
                result = self.pick("fullstack-dev", "--bounded", *extra)
                self.assertEqual((result["selected"]["provider"], result["selected"]["model"]),
                                 ("antigravity", "gemini-4-neon-high"))
                self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_bounded_leaves_other_roles_alone(self):
        for role in ("elon", "architect-pm", "secops-finops", "release-manager"):
            with self.subTest(role=role):
                self.assertEqual(self.chosen(role, "--bounded"), self.chosen(role))

    def test_no_ui_verifier_omits_grok_and_keeps_verifier_order(self):
        # #3055 (owner 2026-12-26): --no-ui keeps VERIFIERS order and never selects Grok
        expected = {(): "claude", ("claude",): "antigravity", ("gemini",): "claude", ("grok",): "claude"}
        for role in ug.VERIFIER_ROLES:
            for author, first in expected.items():
                with self.subTest(role=role, author=author):
                    extra = ("--avoid-family", *author) if author else ()
                    result = self.pick(role, "--no-ui", *extra)
                    self.assertEqual(result["selected"]["provider"], first)
                    self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_a_ui_pr_by_claude_gets_antigravity_never_grok(self):
        for role in ug.VERIFIER_ROLES:
            with self.subTest(role=role):
                result = self.pick(role, "--avoid-family", "claude")
                self.assertEqual((result["selected"]["provider"], result["selected"]["model"]),
                                 ("antigravity", "gemini-4-neon-high"))
                self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_a_ui_pr_by_antigravity_still_gets_claude_first(self):
        for role in ug.VERIFIER_ROLES:
            with self.subTest(role=role):
                self.assertEqual(self.chosen(role, "--avoid-family", "gemini")[0], "claude")

    def test_no_ui_skips_grok_even_when_grok_is_available(self):
        args = ("reviewer", "--no-ui", "--avoid-family", "claude")
        self.assertEqual(self.chosen(*args), ("antigravity", "gemini-4-neon-high"))
        self.assertEqual(self.chosen(*args, grok_live=2), ("antigravity", "gemini-4-neon-high"))

    def test_copilot_is_never_a_candidate(self):
        # #2640 (owner 2026-12-17): Copilot is retired from every chain, the verifier tables and the presets
        self.assertNotIn("gpt", {f for table in (ug.VERIFIERS, ug.REVIEWERS) for fams in table.values() for f in fams})
        for role in ("reviewer", "qa-sdet", "reviewer_strong", "elon", "architect-pm", "secops-finops", "fullstack-dev"):
            for extra in ((), ("--no-ui",), ("--avoid-family", "claude"), ("--avoid-family", "grok")):
                with self.subTest(role=role, extra=extra):
                    self.assertNotIn("copilot", [c["provider"] for c in self.pick(role, *extra)["candidates"]])

class BuilderOrder2509(unittest.TestCase):
    """#2509 (owner 2026-12-13): broad fullstack-dev work walks Claude Opus, Antigravity Neon medium, then Grok.
    --sensitive walks Claude Opus high, then Antigravity Neon high, never Grok. size:L still takes Fable.

    Through main(), the real Grok gate and the committed presets, as TaskFit2372.
    """

    GROK, AGY = TaskFit2372.GROK, TaskFit2372.AGY
    OPUS_HIGH = ("claude", "opus", "high")
    NEON_HIGH = ("antigravity", "gemini-4-neon-high", None)
    HELIUM_HIGH = ("antigravity", "gemini-helium-high", None)
    setUp, pick, chosen = TaskFit2372.setUp, TaskFit2372.pick, TaskFit2372.chosen

    def chain(self, *args, **kwargs):
        return [(c["provider"], c["model"], c.get("effort")) for c in self.pick(*args, **kwargs)["candidates"]]

    def line(self, *args):
        env = {"USAGE_GATE_PRESETS": BuilderCursorRoute.PRESETS, "USAGE_GATE_PROJECT_PRESETS": ""}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
            status = ug.main(["pick", "--role", "fullstack-dev", *args])
        return status, out.getvalue().strip()

    def test_broad_work_walks_gemini_helium_then_claude_opus_then_queues(self):
        self.assertEqual(self.line(), (0, "--agent antigravity --model gemini-helium-high"))
        self.assertEqual(self.chain("fullstack-dev"), [self.HELIUM_HIGH,
                                                       ("claude", "opus", "medium")])
        self.assertEqual(self.chosen("fullstack-dev"), self.AGY)
        self.assertEqual(self.chosen("fullstack-dev", agy="blocked"), ("claude", "opus"))
        self.assertEqual(self.pick("fullstack-dev", claude="blocked", agy="blocked")["queue"], True)

    def test_broad_work_takes_grok_only_on_a_grok_host_with_a_free_slot(self):
        blocked = {"claude": "blocked", "agy": "blocked"}
        for case in ({"grok_live": 2}, {"grok_hosts": ("host-b",)}, {"grok_hosts": ()}):
            with self.subTest(case=case):
                self.assertIsNone(self.chosen("fullstack-dev", **blocked, **case))

    def test_sensitive_walks_neon_high_then_claude_opus_high_and_never_grok(self):
        self.assertEqual(self.line("--sensitive"), (0, "--agent antigravity --model gemini-4-neon-high"))
        self.assertEqual(self.chain("fullstack-dev", "--sensitive"), [self.NEON_HIGH, self.OPUS_HIGH])
        self.assertEqual(self.chosen("fullstack-dev", "--sensitive", agy="blocked"), self.OPUS_HIGH[:2])
        result = self.pick("fullstack-dev", "--sensitive", claude="blocked", agy="blocked")
        self.assertEqual((result["selected"], result["queue"]), (None, True))
        for extra in (("--bounded",), ("--tier", "medium")):  # neither brings Grok or Sonnet back
            with self.subTest(extra=extra):
                self.assertEqual(self.chain("fullstack-dev", "--sensitive", *extra), [self.NEON_HIGH, self.OPUS_HIGH])

    def test_sensitive_and_size_l_takes_neon_high_then_fable_then_opus(self):
        # owner 2026-12-27 (#3106): Strong walks Gemini Neon high first, then Fable high, then Opus high
        self.assertEqual(self.line("--sensitive", "--tier", "strong"), (0, "--agent antigravity --model gemini-4-neon-high"))
        self.assertEqual(self.chain("fullstack-dev", "--sensitive", "--tier", "strong"),
                         [self.NEON_HIGH, ("claude", "fable", "high"), self.OPUS_HIGH])

    def test_unchanged_bounded_strong_coordinator_and_other_roles(self):
        self.assertEqual(self.chain("fullstack-dev", "--bounded"), [self.HELIUM_HIGH,
                                                                    ("claude", "opus", "medium")])
        self.assertEqual(self.chain("fullstack-dev", "--tier", "strong"),
                         [self.NEON_HIGH, ("claude", "fable", "high"), self.OPUS_HIGH])
        self.assertEqual(self.chain("elon"), [self.NEON_HIGH, ("claude", "fable", "medium"), ("claude", "opus", "medium")])
        self.assertEqual(self.chain("fullstack-dev-small"), [self.HELIUM_HIGH,
                                                             ("claude", "haiku", None)])
        self.assertEqual(self.chain("fullstack-dev-small", "--sensitive"), self.chain("fullstack-dev-small"))
        self.assertEqual(self.chosen("release-manager"), self.AGY)
        self.assertEqual(self.chosen("release-manager", agy="blocked"), ("claude", "sonnet"))
        self.assertEqual(self.chosen("support-csm"), ("antigravity", "gemini-4-neon-high"))
        self.assertEqual(self.chosen("support-csm", agy="blocked"), ("claude", "sonnet"))
        self.assertEqual(self.chain("support-csm"), [self.NEON_HIGH, ("claude", "sonnet", "medium")])
        self.assertNotIn("grok", [p for p, _m, _e in self.chain("support-csm")])
        support_blocked = self.pick("support-csm", claude="blocked", agy="blocked")
        self.assertEqual((support_blocked["selected"], support_blocked["queue"]), (None, True))
        self.assertEqual(self.chosen("architect-pm"), ("antigravity", "gemini-4-neon-high"))
        self.assertEqual(self.chosen("architect-pm", "--tier", "strong"), ("claude", "opus"))
        self.assertEqual(self.chosen("secops-finops"), ("claude", "fable"))
        self.assertEqual(self.chosen("reviewer_light"), ("claude", "haiku"))
        self.assertEqual(self.chosen("reviewer_light", "--avoid-family", "gemini"), ("claude", "haiku"))
        self.assertEqual(self.chosen("reviewer_light", "--avoid-family", "claude"), self.AGY)

    def test_a_claude_opus_builder_never_gets_a_claude_opus_verifier(self):
        for builder in ("opus", "claude-opus-5-5", "claude-opus-5-5-medium"):
            for role in ("qa-sdet", "reviewer"):
                with self.subTest(builder=builder, role=role):
                    avoid = ("--avoid-family", "claude", "--avoid-model", builder)
                    # another family has room: Antigravity (VERIFIERS, #3055), never Grok, never Claude
                    self.assertEqual(self.chosen(role, *avoid), ("antigravity", "gemini-4-neon-high"))
                    self.assertEqual(self.chosen(role, *avoid, grok_live=2)[0], "antigravity")
                    # every other family is blocked: a different Claude model, never Opus
                    picked = self.pick(role, *avoid, agy="blocked", grok_live=2)["selected"]
                    self.assertEqual(picked["provider"], "claude")
                    self.assertNotEqual(ug.claude_model(picked["model"]), "opus")


class SalesOpusHigh2672(unittest.TestCase):
    """#2672 (owner 2026-12-19): sales-marketing runs on Claude Opus high, then Antigravity Neon high, then
    queues. Never Sonnet, Haiku, a Light or medium model, or Grok, even when a project preset pins one.

    Through main() and the committed presets, as TaskFit2372.
    """

    OPUS_HIGH, NEON_HIGH = BuilderOrder2509.OPUS_HIGH, BuilderOrder2509.NEON_HIGH
    setUp, pick, chosen, chain = TaskFit2372.setUp, TaskFit2372.pick, TaskFit2372.chosen, BuilderOrder2509.chain

    def main(self, *extra, project=None):
        path = ""
        if project is not None:
            path = os.path.join(self.tmp, "presets.project.json")
            with open(path, "w") as handle:
                json.dump({"roles": {"sales-marketing": project}}, handle)
        env = {"USAGE_GATE_PRESETS": BuilderCursorRoute.PRESETS, "USAGE_GATE_PROJECT_PRESETS": path}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
            status = ug.main(["pick", "--role", "sales-marketing", *extra])
        return status, out.getvalue().strip()

    def test_the_shipped_preset_is_strong_opus_high_then_neon_high(self):
        with open(BuilderCursorRoute.PRESETS) as handle:
            entry = json.load(handle)["roles"]["sales-marketing"]
        self.assertEqual(entry["tier"], "strong")
        self.assertEqual(entry["chain"], [{"provider": "antigravity", "model": "gemini-4-neon-high"},
                                          {"provider": "claude", "model": "opus", "effort": "high"}])

    def test_pick_prints_antigravity_neon_high(self):
        self.assertEqual(self.main(), (0, "--agent antigravity --model gemini-4-neon-high"))

    def test_walks_neon_high_then_opus_high_then_queues(self):
        self.assertEqual(self.chain("sales-marketing"), [self.NEON_HIGH, self.OPUS_HIGH])
        self.assertEqual(self.chosen("sales-marketing"), self.NEON_HIGH[:2])
        self.assertEqual(self.chosen("sales-marketing", agy="blocked"), ("claude", "opus"))
        result = self.pick("sales-marketing", claude="blocked", agy="blocked")
        self.assertEqual((result["selected"], result["queue"]), (None, True))

    def test_no_flag_brings_back_sonnet_haiku_or_grok(self):
        for extra in (("--bounded",), ("--tier", "medium"), ("--sensitive",), ("--no-ui",), ("--skip-model", "opus")):
            with self.subTest(extra=extra):
                for provider, model, effort in self.chain("sales-marketing", *extra):
                    self.assertIn((provider, model, effort), (self.OPUS_HIGH, self.NEON_HIGH))

    def test_a_project_preset_cannot_downgrade_sales(self):
        pinned = {"provider": "claude", "model": "sonnet", "effort": "medium"}
        self.assertEqual(self.main(project=pinned), (0, "--agent antigravity --model gemini-4-neon-high"))
        light = {"tier": "light", "chain": [pinned, {"provider": "claude", "model": "haiku"},
                                            {"provider": "antigravity", "model": "gemini-3.8-flash-medium"},
                                            {"provider": "grok", "model": "grok-4.7"}]}
        status, out = self.main(project=light)
        self.assertNotEqual(status, 0)  # refuses rather than start Sales on a Light model
        self.assertEqual(out, "")
        # a project tier of light makes Sales a builder; --tier medium then must not add Sonnet back
        opus_light = {"tier": "light", "chain": [{"provider": "claude", "model": "opus", "effort": "high"}]}
        for extra in ((), ("--tier", "medium"), ("--bounded",)):
            with self.subTest(extra=extra):
                self.assertEqual(self.main(*extra, project=opus_light), (0, "--agent claude --model opus --effort high"))
                self.assertEqual(self.main(*extra, "--skip-model", "opus", project=opus_light)[1], "")


class UxUatOpusHigh2794(unittest.TestCase):
    """#2794 (owner 2026-12-21): ux-uat uses the exact same Strong Opus high + Antigravity gemini-4-neon-high
    routing as sales-marketing; never Sonnet, Haiku, Light, Cursor, Grok, or Antigravity's Claude pool."""

    OPUS_HIGH, NEON_HIGH = BuilderOrder2509.OPUS_HIGH, BuilderOrder2509.NEON_HIGH
    setUp, pick, chosen, chain = TaskFit2372.setUp, TaskFit2372.pick, TaskFit2372.chosen, BuilderOrder2509.chain

    def main(self, *extra, project=None, role="ux-uat"):
        path = ""
        if project is not None:
            path = os.path.join(self.tmp, "presets.project.json")
            with open(path, "w") as handle:
                json.dump({"roles": {role: project}}, handle)
        env = {"USAGE_GATE_PRESETS": BuilderCursorRoute.PRESETS, "USAGE_GATE_PROJECT_PRESETS": path}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
            status = ug.main(["pick", "--role", role, *extra])
        return status, out.getvalue().strip()

    def test_in_strong_no_grok_and_sales_roles(self):
        self.assertIn("ux-uat", ug.STRONG_NO_GROK)
        self.assertIn("ux-uat", ug.SALES_ROLES)

    def test_walks_neon_high_then_opus_high_then_queues(self):
        self.assertEqual(self.chain("ux-uat"), [self.NEON_HIGH, self.OPUS_HIGH])
        self.assertEqual(self.chosen("ux-uat"), self.NEON_HIGH[:2])
        self.assertEqual(self.chosen("ux-uat", agy="blocked"), ("claude", "opus"))
        result = self.pick("ux-uat", claude="blocked", agy="blocked")
        self.assertEqual((result["selected"], result["queue"]), (None, True))
        self.assertEqual(self.main(), (0, "--agent antigravity --model gemini-4-neon-high"))

    def test_no_flag_brings_back_sonnet_haiku_cursor_or_grok(self):
        for extra in (("--bounded",), ("--tier", "medium"), ("--sensitive",), ("--no-ui",), ("--skip-model", "opus")):
            with self.subTest(extra=extra):
                for provider, model, effort in self.chain("ux-uat", *extra):
                    self.assertIn((provider, model, effort), (self.OPUS_HIGH, self.NEON_HIGH))

    OPUS_MEDIUM = ("claude", "opus", "medium")

    def test_muggle_walks_neon_high_then_opus_medium_then_queues(self):
        """#3147 (owner 2026-12-28): the blind walker takes Antigravity gemini-4-neon-high, then Claude Opus medium.
        It never takes Opus high, Sonnet, Light, Cursor or Grok."""
        self.assertIn("muggle", ug.STRONG_NO_GROK)
        self.assertIn("muggle", ug.SALES_ROLES)
        self.assertEqual(self.chain("muggle"), [self.NEON_HIGH, self.OPUS_MEDIUM])
        self.assertEqual(self.chosen("muggle"), self.NEON_HIGH[:2])
        self.assertEqual(self.chosen("muggle", agy="blocked"), ("claude", "opus"))
        result = self.pick("muggle", claude="blocked", agy="blocked")
        self.assertEqual((result["selected"], result["queue"]), (None, True))
        for extra in (("--bounded",), ("--tier", "medium"), ("--sensitive",), ("--no-ui",), ("--skip-model", "opus")):
            with self.subTest(extra=extra):
                self.assertEqual(self.chain("muggle", *extra), [self.NEON_HIGH, self.OPUS_MEDIUM])

    def test_a_project_preset_cannot_put_muggle_on_opus_high(self):
        high = {"provider": "claude", "model": "opus", "effort": "high"}
        medium = {"provider": "claude", "model": "opus", "effort": "medium"}
        self.assertEqual(self.main(role="muggle", project={"chain": [high]}), (4, ""))
        self.assertEqual(self.main(role="muggle", project={"chain": [high, medium]}),
                         (0, "--agent claude --model opus --effort medium"))

    def test_the_shipped_presets_name_both_roles_with_their_models(self):
        """#3049: read from the file itself, because load_presets() fills in a default when a role is missing."""
        with open(BuilderCursorRoute.PRESETS) as handle:
            roles = json.load(handle)["roles"]
        for role, models in (("ux-uat", ug.SALES_MODELS), ("muggle", ug.MUGGLE_MODELS)):
            with self.subTest(role=role):
                self.assertIn(role, roles)
                self.assertEqual(roles[role]["tier"], "strong")
                self.assertEqual(tuple((e["provider"], e["model"], e.get("effort")) for e in roles[role]["chain"]),
                                 models)

    def test_an_older_preset_file_without_the_roles_still_routes_them(self):
        with open(BuilderCursorRoute.PRESETS) as handle:
            presets = json.load(handle)
        for role in ("ux-uat", "muggle"):
            del presets["roles"][role]
        path = os.path.join(self.tmp, "presets.json")
        with open(path, "w") as handle:
            json.dump(presets, handle)
        with mock.patch.object(BuilderCursorRoute, "PRESETS", path):
            for role in ("ux-uat", "muggle"):
                with self.subTest(role=role):
                    self.assertEqual(self.main(role=role), (0, "--agent antigravity --model gemini-4-neon-high"))
            self.assertEqual(self.chain("muggle"), [self.NEON_HIGH, self.OPUS_MEDIUM])

    def test_a_preset_with_no_allowed_model_is_refused_for_both_roles(self):
        sonnet = {"provider": "claude", "model": "sonnet", "effort": "medium"}
        grok = {"provider": "grok", "model": "grok-4.7"}
        neon = {"provider": "antigravity", "model": "gemini-4-neon-high"}
        for role in ("ux-uat", "muggle"):
            for chain in ([sonnet], [grok], [sonnet, grok], []):
                with self.subTest(role=role, chain=chain):
                    self.assertEqual(self.main(role=role, project={"chain": chain}), (4, ""))
            with self.subTest(role=role, chain="sonnet and grok before Neon high"):
                self.assertEqual(self.main(role=role, project={"chain": [sonnet, grok, neon]}),
                                 (0, "--agent antigravity --model gemini-4-neon-high"))

    def test_rejects_and_drops_downgraded_presets(self):
        pinned = {"provider": "claude", "model": "sonnet", "effort": "medium"}
        self.assertEqual(self.main(project=pinned), (0, "--agent antigravity --model gemini-4-neon-high"))
        bad_chains = (
            {"tier": "light", "chain": [pinned, {"provider": "claude", "model": "haiku"},
                                        {"provider": "antigravity", "model": "gemini-3.8-flash-medium"},
                                        {"provider": "antigravity", "model": "gemini-helium-high"},
                                        {"provider": "antigravity", "model": "claude-opus-5-5-high"},
                                        {"provider": "cursor", "model": "grok-4.7-high"},
                                        {"provider": "grok", "model": "grok-4.7"}]},
            {"tier": "workhorse", "chain": [{"provider": "grok", "model": "grok-4.7"}]},
            {"tier": "workhorse", "chain": [{"provider": "cursor", "model": "grok-4.7-high"}]},
            {"tier": "workhorse", "chain": [{"provider": "claude", "model": "haiku"}]},
            {"tier": "workhorse", "chain": [{"provider": "claude", "model": "sonnet", "effort": "medium"}]},
        )
        for bad in bad_chains:
            with self.subTest(bad=bad):
                status, out = self.main(project=bad)
                self.assertEqual((status, out), (4, ""))
        mixed = {"tier": "strong", "chain": [
            {"provider": "grok", "model": "grok-4.7"},
            {"provider": "cursor", "model": "grok-4.7-high"},
            {"provider": "claude", "model": "sonnet", "effort": "medium"},
            {"provider": "claude", "model": "haiku"},
            {"provider": "antigravity", "model": "claude-opus-5-5-high"},
            {"provider": "antigravity", "model": "gemini-3.8-flash-medium"},
            {"provider": "antigravity", "model": "gemini-4-neon-high"},
        ]}
        self.assertEqual(self.main(project=mixed), (0, "--agent antigravity --model gemini-4-neon-high"))
        opus_light = {"tier": "light", "chain": [{"provider": "claude", "model": "opus", "effort": "high"}]}
        for extra in ((), ("--tier", "medium"), ("--bounded",)):
            with self.subTest(extra=extra):
                self.assertEqual(self.main(*extra, project=opus_light), (0, "--agent claude --model opus --effort high"))
                self.assertEqual(self.main(*extra, "--skip-model", "opus", project=opus_light)[1], "")


class PrReviewNonUi2372(unittest.TestCase):
    """The pr-review.sh file check that decides whether pick gets --no-ui."""

    SCRIPT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "pr-review.sh"))

    def non_ui(self, *paths):
        body = 'eval "$(sed -n \'/^review_is_non_ui() {/,/^}/p\' "$1")"; PR_REVIEW_DIR=$(dirname "$1"); review_is_non_ui "$2"'
        return subprocess.run(["bash", "-c", body, "bash", self.SCRIPT, "\n".join(paths)]).returncode == 0

    def test_server_script_test_and_doc_changes_are_non_ui(self):
        self.assertTrue(self.non_ui("script/usage-gate.py", "docs/a.md", "web/src/lib/a.ts"))

    def test_one_ui_file_makes_the_pr_ui(self):
        for path in ("web/src/components/a.ts", "web/a.tsx", "web/src/app/api/route.ts", "web/locales/tw/a.json",
                     "ios/App/Info.plist", "App/View.swift", "App/Localizable.xcstrings"):
            with self.subTest(path=path):
                self.assertFalse(self.non_ui("script/a.sh", path))

    def test_an_empty_list_counts_as_ui(self):
        self.assertFalse(self.non_ui())


class GrokBlockReason2335(unittest.TestCase):
    """#2335: grok_result names the cause of the block."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.path = os.path.join(self.tmp, "grok-exhausted.json")

    def result(self):
        with mock.patch.object(ug, "GROK_BLOCK_FILE", self.path):
            return ug.grok_result()

    def test_a_weekly_block_says_weekly_limit(self):
        ug.record_grok_exhausted("You hit your weekly limit.", path=self.path)
        row = self.result()
        self.assertEqual(row["verdict"], "blocked")
        self.assertIn("weekly limit", row["reason"])

    def test_a_402_block_says_usage_balance_exhausted(self):
        ug.record_grok_exhausted("402 usage balance exhausted", path=self.path)
        self.assertIn("usage balance exhausted (402)", self.result()["reason"])

    def test_an_old_file_without_a_reason_still_reads_as_blocked(self):
        with open(self.path, "w") as handle:
            json.dump({"until": time.time() + 600}, handle)
        row = self.result()
        self.assertEqual(row["verdict"], "blocked")
        self.assertIn("usage balance exhausted (402)", row["reason"])

    def test_a_later_402_keeps_the_weekly_reason(self):
        ug.record_grok_exhausted("You hit your weekly limit.", path=self.path)
        ug.record_grok_exhausted("402 usage balance exhausted", path=self.path)
        self.assertIn("weekly limit", self.result()["reason"])


if __name__ == "__main__":
    unittest.main()


class WorkerCeiling2515(unittest.TestCase):
    """Owner 2026-12-13 (#2515): worker Antigravity starts stop at 90% weekly; elon keeps 95."""

    NEON = "gemini-4-neon-high"

    def check(self, pct, role=None, workers=()):
        pools = {"gemini-pro": {"pct": pct, "resets_at": FUT, "observed_at": NOW}}
        args = ["check", "--provider", "antigravity", "--model", self.NEON] + (["--role", role] if role else [])
        with mock.patch.dict(ug.READERS, {"antigravity": lambda: pools}), \
                mock.patch.object(ug, "live_workers", return_value=list(workers)), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            status = ug.main(args)
        return status, json.loads(out.getvalue())

    def pick(self, role, pct, workers=()):
        pools = {"gemini-pro": {"pct": pct, "resets_at": FUT, "observed_at": NOW}}
        with mock.patch.dict(ug.READERS, {"antigravity": lambda: pools}), \
                mock.patch.object(ug, "live_workers", return_value=list(workers)), \
                mock.patch.object(ug, "role_chain", return_value=(
                    [{"provider": "antigravity", "model": self.NEON}], False)), \
                mock.patch.object(ug, "is_builder_role", return_value=False), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                contextlib.redirect_stderr(io.StringIO()):
            return ug.pick(role, None, None, None, None)["selected"]

    def test_config_holds_the_worker_ceiling_beside_the_ceiling(self):
        config = ug.load_config()
        self.assertEqual(config["worker_ceilings"], {"antigravity": 90})
        self.assertEqual(config["ceilings"]["antigravity"], 95)

    def test_workers_are_allowed_under_90_and_blocked_from_90(self):
        for role in (None, "fullstack-dev", "qa-sdet"):
            with self.subTest(role=role):
                status, row = self.check(89, role)
                self.assertEqual((status, row["verdict"], row["ceiling"]), (0, "allowed", 90.0))
                status, row = self.check(90, role)
                self.assertEqual((status, row["verdict"], row["reason"]), (3, "blocked", "pool ceiling"))

    def test_one_live_worker_reserve_blocks_a_worker_at_89(self):
        status, row = self.check(89, "fullstack-dev", workers=[{"agent": "antigravity", "model": "gemini-3.8-flash"}])
        self.assertEqual((status, row["verdict"], row["reserve"]), (3, "blocked", 1.0))

    def test_elon_keeps_the_95_ceiling(self):
        for pct in (90, 94):
            with self.subTest(pct=pct):
                status, row = self.check(pct, "elon")
                self.assertEqual((status, row["verdict"], row["ceiling"]), (0, "allowed", 95.0))
        self.assertEqual(self.check(95, "elon")[0], 3)

    def test_pick_gives_elon_antigravity_and_queues_a_worker_between_90_and_95(self):
        self.assertEqual(self.pick("release-manager", 89)["provider"], "antigravity")
        for pct in (90, 94):
            with self.subTest(pct=pct):
                self.assertEqual(self.pick("elon", pct)["model"], self.NEON)
                self.assertIsNone(self.pick("release-manager", pct))
        self.assertIsNone(self.pick("release-manager", 89, workers=[{"agent": "antigravity", "model": "x"}]))

    def test_pick_keeps_95_for_elon_when_a_tier_renames_the_preset(self):
        seen = []
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": BuilderCursorRoute.PRESETS,
                                          "USAGE_GATE_PROJECT_PRESETS": ""}), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: seen.append(k.get("role")) or {
                "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stderr(io.StringIO()):
            ug.pick("elon", None, None, None, None, tier="strong")
        self.assertTrue(seen)
        self.assertEqual(set(seen), {"elon"})

    def test_an_explicit_ceiling_still_overrides_both(self):
        pools = {"gemini-pro": {"pct": 92, "resets_at": FUT, "observed_at": NOW}}
        with mock.patch.dict(ug.READERS, {"antigravity": lambda: pools}), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            self.assertEqual(ug.run("antigravity", None, 95, now=NOW, model=self.NEON, role="fullstack-dev")["verdict"],
                             "allowed")


class GrokFirst2539(unittest.TestCase):
    """#3055 (owner 2026-12-26) supersedes #2539: Grok is demoted from automatic routing.
    Cross-family reviewers and verifiers pick Antigravity for Claude authors and Claude for
    Antigravity/Grok authors, with or without --no-ui. GROK_MAX_LIVE remains 2 for explicit runs."""

    GROK, AGY = TaskFit2372.GROK, ("antigravity", "gemini-4-neon-high")

    def setUp(self):
        self.fit = TaskFit2372()
        self.fit.setUp()
        self.addCleanup(self.fit.doCleanups)

    def chosen(self, *args, **kwargs):
        return self.fit.chosen(*args, **kwargs)

    def test_tables_omit_grok_for_claude_and_gemini_authors(self):
        self.assertEqual(ug.GROK_MAX_LIVE, 2)
        self.assertEqual(ug.VERIFIERS, {"claude": ("gemini",), "gemini": ("claude",), "grok": ("claude", "gemini")})
        self.assertEqual(ug.REVIEWERS, ug.VERIFIERS)

    def test_claude_author_gets_antigravity_with_and_without_no_ui(self):
        for role in ug.VERIFIER_ROLES:
            for extra in ((), ("--no-ui",)):
                with self.subTest(role=role, extra=extra):
                    self.assertEqual(self.chosen(role, "--avoid-family", "claude", *extra), self.AGY)

    def test_no_ui_without_an_author_picks_claude_never_grok(self):
        for role in ug.VERIFIER_ROLES:
            with self.subTest(role=role):
                self.assertEqual(self.chosen(role, "--no-ui")[0], "claude")
                providers = [c["provider"] for c in self.fit.pick(role, "--no-ui")["candidates"]]
                self.assertNotIn("grok", providers)

    def test_a_claude_author_always_gets_antigravity_regardless_of_grok_slots(self):
        args = ("reviewer", "--avoid-family", "claude")
        for grok_live in (0, 1, 2):
            with self.subTest(grok_live=grok_live):
                self.assertEqual(self.chosen(*args, grok_live=grok_live), self.AGY)

    def test_blocked_grok_falls_back_to_antigravity(self):
        for role in ug.VERIFIER_ROLES:
            for extra in ((), ("--no-ui",)):
                args = (role, "--avoid-family", "claude", *extra)
                with self.subTest(role=role, extra=extra):
                    self.assertEqual(self.chosen(*args, grok_live=2), self.AGY)
                    self.assertEqual(self.chosen(*args, grok_hosts=("host-b",)), self.AGY)
                    grok_file = os.path.join(self.fit.tmp, "grok.json")
                    for text in ("402 Payment Required: usage balance exhausted", "You hit your weekly limit."):
                        if os.path.exists(grok_file):
                            os.unlink(grok_file)
                        ug.record_grok_exhausted(text, path=grok_file)
                        with mock.patch.object(ug, "GROK_BLOCK_FILE", grok_file):
                            self.assertEqual(self.chosen(*args), self.AGY)

    def test_a_grok_author_still_skips_grok(self):
        for role in ug.VERIFIER_ROLES:
            for extra in ((), ("--no-ui",)):
                with self.subTest(role=role, extra=extra):
                    result = self.fit.pick(role, "--avoid-family", "grok", *extra)
                    self.assertEqual(result["selected"]["provider"], "claude")

    def test_no_ui_qa_sdet_without_an_author_skips_grok_off_grok_hosts(self):
        # worker-startup refuses Grok on a host outside grok_hosts, so the pick must not choose it there
        for hosts in (("host-b",), ()):
            with self.subTest(grok_hosts=hosts):
                self.assertNotEqual(self.chosen("qa-sdet", "--no-ui", grok_hosts=hosts)[0], "grok")

    def test_a_reviewer_skips_grok_without_the_grok_cli_on_this_host(self):
        with mock.patch.object(ug, "grok_cli_here", return_value=False):
            for extra in ((), ("--no-ui",)):
                with self.subTest(extra=extra):
                    self.assertEqual(self.chosen("reviewer", "--avoid-family", "claude", *extra), self.AGY)

class ReviewerStrong2533(unittest.TestCase):
    """#2533 + #3216: the reviewer_strong preset chain (Opus ahead of Fable by default), repeatable --failed, cli_args."""

    LADDER = [("claude", "opus", ["--model", "opus", "--effort", "high"]),
              ("claude", "fable", ["--model", "fable", "--effort", "high"]),
              ("antigravity", "gemini-4-neon-high", ["--model", "gemini-4-neon-high"])]

    def setUp(self):
        self.fit = TaskFit2372()
        self.fit.setUp()
        self.addCleanup(self.fit.doCleanups)

    def test_each_failed_pair_steps_to_the_next_configured_candidate(self):
        failed = []
        for provider, model, cli_args in self.LADDER:
            with self.subTest(failed=failed):
                result = self.fit.pick("reviewer_strong", *failed)
                selected = result["selected"]
                self.assertEqual((selected["provider"], selected["model"], selected["cli_args"]),
                                 (provider, model, cli_args))
            failed += ["--failed", f"{provider}:{model}"]
        result = self.fit.pick("reviewer_strong", *failed)
        self.assertIsNone(result["selected"])
        self.assertTrue(all(c["failed"] for c in result["candidates"]))

    def test_the_chain_comes_from_the_committed_presets_in_order(self):
        candidates = self.fit.pick("reviewer_strong")["candidates"]
        self.assertEqual([(c["provider"], c["model"]) for c in candidates], [(p, m) for p, m, _ in self.LADDER])

    def test_a_failed_pair_blocks_only_that_model_not_its_family(self):
        result = self.fit.pick("reviewer_strong", "--failed", "claude:opus")
        by_model = {c["model"]: c for c in result["candidates"]}
        self.assertTrue(by_model["opus"]["failed"])
        self.assertFalse(by_model["fable"]["failed"])
        self.assertEqual(result["selected"]["model"], "fable")

    def test_malformed_failed_exits_2_with_a_clear_message(self):
        for value in ("claudefable", ":fable", "claude:", ":"):
            with self.subTest(value=value), contextlib.redirect_stdout(io.StringIO()), \
                    contextlib.redirect_stderr(io.StringIO()) as err:
                with self.assertRaises(SystemExit) as exit_:
                    ug.main(["pick", "--role", "reviewer_strong", "--failed", value])
                self.assertEqual(exit_.exception.code, 2)
                self.assertIn("--failed", err.getvalue())
                self.assertIn("provider:model", err.getvalue())

    def test_failed_also_skips_the_same_family_claude_fallback(self):
        blocked = {"agy": "blocked", "grok_live": 2}
        self.assertEqual(self.fit.chosen("reviewer", "--avoid-family", "claude", **blocked), ("claude", "sonnet"))
        self.assertEqual(self.fit.chosen("reviewer", "--avoid-family", "claude", "--failed", "claude:sonnet",
                                         **blocked), ("claude", "opus"))
        self.assertEqual(self.fit.chosen("reviewer", "--avoid-family", "claude", "--failed", "claude:sonnet",
                                         "--failed", "claude:opus", **blocked), ("claude", "fable"))

    def test_text_output_is_unchanged(self):
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": BuilderCursorRoute.PRESETS,
                                          "USAGE_GATE_PROJECT_PRESETS": ""}), \
                mock.patch.object(ug, "run", side_effect=lambda p, *a, **k: {
                    "provider": p, "verdict": "allowed", "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
            ug.main(["pick", "--role", "reviewer_strong", "--failed", "claude:opus"])
        self.assertEqual(out.getvalue().strip(), "--agent claude --model fable --effort high")

    def test_max_per_host_overrides_the_grok_live_limit(self):
        with mock.patch.object(ug, "grok_blocked_until", return_value=None), \
                mock.patch.object(ug, "remote_host", return_value=None), \
                mock.patch.object(ug, "live_workers", return_value=[{"agent": "grok"}] * 2):
            self.assertEqual(ug.grok_result()["verdict"], "blocked")  # default GROK_MAX_LIVE
            self.assertEqual(ug.grok_result(max_live=3)["verdict"], "allowed")
            self.assertEqual(ug.grok_result(max_live=2)["verdict"], "blocked")

    def test_a_preset_max_per_host_is_ignored_when_grok_is_omitted_from_pick(self):
        with open(BuilderCursorRoute.PRESETS) as handle:
            presets = json.load(handle)
        chain = presets["roles"]["reviewer_strong"]["chain"]
        chain.append({"provider": "grok", "model": "grok-4.7", "max_per_host": 3})
        path = os.path.join(self.fit.tmp, "presets.json")
        with open(path, "w") as handle:
            json.dump(presets, handle)
        failed = ("--failed", "claude:fable", "--failed", "claude:opus")
        with mock.patch.object(BuilderCursorRoute, "PRESETS", path):
            self.assertIsNone(self.fit.chosen("reviewer_strong", *failed, grok_live=0, agy="blocked"))
            self.assertEqual(self.fit.chosen("reviewer_strong", *failed, grok_live=0),
                             ("antigravity", "gemini-4-neon-high"))


class DotfilesBuilds2703(unittest.TestCase):
    """#2703: a dotfiles code build starts on Claude Opus high, then Neon high, never Sonnet. Docs stay Light."""

    DOTFILES = "mingster/dotfiles"
    CODE = "## Allowed files\n- `script/usage-gate.py`\n- `changelog.d/x.md`\n"
    HOOK = "## Allowed files\n- `templates/agent-team/.claude/hooks/guard-bash.py`\n"
    DOCS = "## Allowed files\n- `docs/agents/team-reference.md`\n- changelog.d/x.md (fragment)\n"

    @classmethod
    def setUpClass(cls):
        path = os.path.join(os.path.dirname(__file__), "..", "fleet-watch.py")
        fw_spec = importlib.util.spec_from_file_location("fw_2703", path)
        cls.fw = importlib.util.module_from_spec(fw_spec)
        fw_spec.loader.exec_module(cls.fw)

    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root, True)
        for name, value in (("_with_preamble", lambda text, _role, **_kwargs: text), ("local_repo_selector", lambda root: root),
                            ("pr_base_ref", lambda _root, branch: branch), ("run_gh", lambda *_a, **_k: 0),
                            ("brief_lint_missing", lambda *_a, **_k: []), ("log_fleet_watch", lambda *_a, **_k: None)):
            patcher = mock.patch.object(self.fw, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.config = {"issue_scan": {"run": "run_x", "agent": "claude", "model": "sonnet",
                                      "repo_roots": {self.DOTFILES: self.root, "o/app": self.root}}}

    def issue(self, body, *labels):
        return {"number": 7, "title": "t", "body": body, "labels": [{"name": n} for n in labels]}

    def start(self, body, *labels, repo=DOTFILES):
        command = self.fw.build_issue_start_command(self.config, repo, self.issue(body, *labels))
        title = command[command.index("--title") + 1]
        return title.split("|")[1], {f for f in ("--sensitive", "--bounded", "--agent") if f in command}

    def test_code_and_hook_builds_start_sensitive_whatever_their_size(self):
        for body in (self.CODE, self.HOOK, "no file list"):
            # worker-startup.sh reads the "builder" title as fullstack-dev when it picks
            for labels, role in (((), "builder"), (("size:S",), "fullstack-dev"), (("size:M",), "builder")):
                with self.subTest(body=body, labels=labels):
                    self.assertEqual(self.start(body, *labels), (role, {"--sensitive"}))

    def test_docs_only_dotfiles_keeps_the_light_tier(self):
        self.assertEqual(self.start(self.DOCS, "size:S"), ("fullstack-dev-small", {"--bounded"}))

    def test_other_repos_are_unchanged(self):
        self.assertEqual(self.start(self.CODE, "size:S", repo="o/app"), ("fullstack-dev-small", {"--bounded"}))

    def test_agent_brief_comment_file_list_wins_over_the_body(self):
        issue = {**self.issue(self.DOCS), "comments": [{"body": "## Acceptance\n- [ ] x\n" + self.CODE}]}
        self.assertTrue(self.fw.dotfiles_code_build(self.DOTFILES, issue))

    def test_every_accepted_allowed_files_form_is_read(self):
        forms = ("**Allowed files:**\n- {}\n", "**Allowed files:** {}\n", "Allowed files: {}\n",
                 "## Allowed files\n{}\n", "## Allowed files\n- `{}` (add a `role:ops` note)\n",
                 "## Allowed files\n- {}\n\n**Out of scope:**\n- script/other.py\n",
                 "## Allowed files\n- {}\n\n### Notes\nscript/other.py\n",
                 "```\n## Allowed files\n- script/example.py\n```\n## Allowed files\n- {}\n")
        for form in forms:
            for path, code in (("script/usage-gate.py", True), ("docs/agents/team-reference.md", False)):
                with self.subTest(form=form, path=path):
                    issue = self.issue(form.format(path))
                    self.assertEqual(self.fw.dotfiles_code_build(self.DOTFILES, issue), code)
        unbackticked = self.issue("## Allowed files\n- docs/a.md and script/foo.py\n")
        self.assertTrue(self.fw.dotfiles_code_build(self.DOTFILES, unbackticked))

    def test_a_truncated_pr_file_list_counts_as_code(self):
        files = [{"path": "docs/%d.md" % i} for i in range(100)]
        pr = {"number": 8, "headRefOid": "a" * 40, "files": files, "comments": []}
        self.assertIn("--sensitive", self.fw.build_rework_start_command(self.config, self.DOTFILES, pr))

    def test_rework_of_a_code_pr_is_sensitive_and_a_docs_pr_is_not(self):
        for path, expected in (("script/fleet-watch.py", True), ("docs/a.md", False)):
            pr = {"number": 8, "headRefOid": "a" * 40, "files": [{"path": path}], "comments": []}
            with self.subTest(path=path):
                command = self.fw.build_rework_start_command(self.config, self.DOTFILES, pr)
                self.assertEqual("--sensitive" in command, expected)

    def test_the_gate_walks_neon_high_then_opus_and_never_sonnet(self):
        fit = TaskFit2372()
        fit.setUp()
        self.addCleanup(fit.doCleanups)
        for tier in ((), ("--tier", "medium")):
            with self.subTest(tier=tier):
                flags = ("--sensitive", *tier)
                self.assertEqual(fit.chosen("fullstack-dev", *flags), ("antigravity", "gemini-4-neon-high"))
                self.assertEqual(fit.chosen("fullstack-dev", *flags, agy="blocked"), ("claude", "opus"))
                models = [c["model"] for c in fit.pick("fullstack-dev", *flags)["candidates"]]
                self.assertNotIn("sonnet", models)

    def scan(self, repo, body):
        picks, starts = [], []

        def picker(role, **kwargs):
            picks.append((role, kwargs.get("sensitive", False)))
            model = "opus" if kwargs.get("sensitive") else "sonnet"
            return {"selected": {"provider": "claude", "model": model}}

        issue = {**self.issue("## Acceptance criteria\n- x\n" + body, "ready-for-agent", "role:ops", "size:S"),
                 "createdAt": "2026-01-01T00:00:00Z"}
        config = {"issue_scan": {**self.config["issue_scan"], "enabled": True, "repos": [repo],
                                 "from_terminal": "term_c", "host": "local"},
                  "host_caps": {"local": 4}, "work_order": None}
        _notices, log = self.fw.issue_scan_pass(
            config, {"issue_scan_backlog_sweep_at": NOW}, NOW, [], list_issues=lambda _r: [issue],
            pr_fetch=lambda _r: [], gate_check=lambda _c: True, pick_fn=picker, inventory_ok=True,
            admit_fn=lambda *_a: {"admitted": True, "occupied": 0},
            start_worker=lambda command: starts.append(command) or 0, start_detached=lambda *_a, **_k: 0)
        self.assertEqual(len(starts), 1, log)
        return picks, starts[0][starts[0].index("--model") + 1]

    def test_role_ops_code_unit_leaves_the_release_manager_sonnet(self):
        self.assertEqual(self.scan(self.DOTFILES, self.CODE), ([("fullstack-dev", True)], "opus"))

    def test_role_ops_docs_or_other_repo_keeps_the_role_pick(self):
        for repo, body in ((self.DOTFILES, self.DOCS), (self.DOTFILES, ""), ("o/app", self.CODE)):
            with self.subTest(repo=repo, body=body):
                self.assertEqual(self.scan(repo, body), ([("release-manager", False)], "sonnet"))


class AntigravityHelium2727(unittest.TestCase):
    """#2727 (owner 2026-12-20): Coordinator, Planner, Reviewer and Sales stay on gemini-4-neon-high;
    all remaining roles (executors and Light) switch to gemini-helium-high."""

    PRESETS = BuilderCursorRoute.PRESETS
    NEON_ROLES = ("elon", "architect-pm", "secops-finops", "qa-sdet", "sales-marketing", "ux-uat", "muggle",
                  "reviewer", "reviewer_strong", "fullstack-dev-sensitive", "fullstack-dev-strong", "support-csm")
    HELIUM_ROLES = ("fullstack-dev", "fullstack-dev-small", "tech-lead", "release-manager")

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_helium_pool_mapping_and_banner_and_unknown_rejection(self):
        for name in ("gemini-helium-high", "Gemini Helium (High)", "Gemini 4 Helium (High)"):
            with self.subTest(name=name):
                self.assertEqual(ug.antigravity_pool(name), "gemini-pro")
        self.assertEqual(ug.antigravity_pool("gemini-3.8-flash-medium"), "gemini-flash")
        for bad in ("gemini-unknown-high", "Gemini Unknown (High)", "helium-high"):
            with self.subTest(bad=bad):
                self.assertIsNone(ug.antigravity_pool(bad))
        payload = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": "Gemini Helium (High)", "quotaInfo": {"remainingFraction": 0.7,
                                                            "resetTime": "2026-12-25T00:00:00Z"}}]}}}
        pools = ug.antigravity_pools(fetch=lambda: payload)
        self.assertEqual(set(pools), {"gemini-pro"})
        self.assertAlmostEqual(pools["gemini-pro"]["pct"], 30)
        parsed = ug.parse_quota_banner("Gemini Helium (High) quota reached. Resets in 2h", NOW)
        self.assertEqual(parsed, ("gemini-pro", NOW + 7200))

    def test_unknown_gemini_model_is_rejected_by_pick(self):
        path = os.path.join(self.tmp, "presets.json")
        with open(path, "w") as handle:
            json.dump({"roles": {"dev": {"chain": [{"provider": "antigravity", "model": "gemini-unknown-high"}]}}}, handle)
        with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": path, "USAGE_GATE_PROJECT_PRESETS": ""}), \
                mock.patch.object(ug, "run", return_value={"provider": "antigravity", "verdict": "allowed",
                                                           "ceiling": 95, "weekly_used": 10, "reserve": 0}), \
                mock.patch.object(ug, "antigravity_models", return_value={"gemini-helium-high", "gemini-4-neon-high"}):
            result = ug.pick("dev", None, None, None, None)
        self.assertIsNone(result["selected"])
        self.assertEqual(result["candidates"][0]["verdict"], "model not recognized")

    def test_helium_is_classified_as_strong_and_grok_pause_is_active(self):
        with open(os.path.join(os.path.dirname(ug.__file__), "usage-gate.config.json")) as handle:
            cfg = json.load(handle)
        self.assertIn("helium", cfg["strong_models"])
        self.assertTrue(any(p.get("provider") == "grok" and "#3055" in p.get("reason", "") for p in cfg["pauses"]))
        self.assertEqual(ug.worker_weight({"model": "gemini-helium-high"}), 2.0)

    def test_presets_split_neon_and_helium_by_role(self):
        with open(self.PRESETS) as handle:
            presets = json.load(handle)
        roles = presets["roles"]
        for role in self.NEON_ROLES:
            agy = [e["model"] for e in roles[role]["chain"] if e["provider"] == "antigravity"]
            self.assertEqual(agy, ["gemini-4-neon-high"], role)
        for role in self.HELIUM_ROLES:
            agy = [e["model"] for e in roles[role]["chain"] if e["provider"] == "antigravity"]
            self.assertEqual(agy, ["gemini-helium-high"], role)
        self.assertEqual(presets["tiers"]["light"]["antigravity"]["model"], "gemini-helium-high")

    def test_pick_with_claude_paused_or_blocked_selects_helium_for_executors_and_neon_for_core_roles(self):
        during = ug.datetime(2026, 12, 20, 12, 0).timestamp()
        reading = {"pct": 10, "resets_at": during + 86400, "observed_at": during}
        agy = {"gemini-pro": reading, "gemini-flash": reading, "claude": reading}
        with open(ug.CONFIG) as handle:
            cfg = json.load(handle)
        cfg["pauses"] = [{"provider": "claude", "until": "2026-12-21", "reason": "test pause"}]
        paused_cfg = os.path.join(self.tmp, "paused-usage-gate.config.json")
        with open(paused_cfg, "w") as handle:
            json.dump(cfg, handle)
        with mock.patch.object(ug, "STATE", self.tmp), \
                mock.patch.object(ug, "CONFIG", paused_cfg), \
                mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": self.PRESETS, "USAGE_GATE_PROJECT_PRESETS": ""}), \
                mock.patch.dict(ug.READERS, {"claude": lambda: reading, "antigravity": lambda: agy}), \
                mock.patch.object(ug, "active_pause", real_active_pause), \
                mock.patch.object(ug, "live_workers",
                                  side_effect=lambda p, *a: rows(2) if p == "grok" else []), \
                mock.patch.object(ug, "antigravity_models", return_value={"gemini-4-neon-high"}), \
                mock.patch.object(ug.time, "time", return_value=during):
            for role, kwargs, expected_model in (
                ("fullstack-dev", {}, "gemini-helium-high"),
                ("fullstack-dev", {"sensitive": True}, "gemini-4-neon-high"),
                ("fullstack-dev", {"tier": "strong"}, "gemini-4-neon-high"),
                ("fullstack-dev-small", {}, "gemini-helium-high"),
                ("tech-lead", {}, "gemini-helium-high"),
                ("release-manager", {}, "gemini-helium-high"),
                ("support-csm", {}, "gemini-4-neon-high"),
            ):
                with self.subTest(role=role, kwargs=kwargs):
                    sel = ug.pick(role, None, None, None, None, **kwargs)["selected"]
                    self.assertEqual((sel["provider"], sel["model"]), ("antigravity", expected_model))
            for role, avoid in (
                ("qa-sdet", "claude"),
                ("sales-marketing", None),
                ("reviewer", "claude"),
                ("elon", None),
                ("architect-pm", None),
                ("secops-finops", None),
            ):
                with self.subTest(role=role, avoid=avoid):
                    sel = ug.pick(role, avoid, None, None, None)["selected"]
                    self.assertEqual((sel["provider"], sel["model"]), ("antigravity", "gemini-4-neon-high"))


class AgyNonClaudePriority2790(unittest.TestCase):
    """#2790 (owner 2026-12-21): agy prefers non-Claude Gemini; Grok PRs allow Gemini review;
    Antigravity Claude pool is strictly last resort after direct Claude CLI and Grok."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def _pick(self, role, *extra, claude="allowed", agy="allowed", agy_by_model=None, grok_live=0,
              presets_path=None, grok_cli=True, pace_by_model=None, host="host-a", grok_hosts=("host-a",)):
        real_run = VerifierTable1305.real_run
        agy_by_model = agy_by_model or {}
        pace_by_model = pace_by_model or {}

        def fake_run(provider, *args, **kwargs):
            if provider == "grok":
                return real_run(provider, *args, **kwargs)
            model = kwargs.get("model")
            verdict = claude if provider == "claude" else agy_by_model.get(model, agy)
            row = {"provider": provider, "verdict": verdict, "ceiling": 95, "reserve": 0,
                   "weekly_used": 96 if verdict == "blocked" else 10}
            if provider == "antigravity" and model in pace_by_model:
                row["pace"] = pace_by_model[model]
            return row

        fleet = os.path.join(self.tmp, "fleet.json")
        with open(fleet, "w") as handle:
            json.dump({"grok_hosts": list(grok_hosts)}, handle)
        env = {"USAGE_GATE_PRESETS": presets_path or BuilderCursorRoute.PRESETS, "FLEET_PULL_CONFIG": fleet,
               "USAGE_GATE_PROJECT_PRESETS": ""}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=[{"agent": "grok"}] * grok_live), \
                mock.patch.object(ug, "remote_host", return_value=None), \
                mock.patch.object(ug, "grok_cli_here", return_value=grok_cli), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
            rc = ug.main(["pick", "--role", role, "--json", "--host", host, *extra])
        return rc, json.loads(out.getvalue())

    def test_grok_builder_with_claude_blocked_picks_non_claude_gemini_across_review_roles(self):
        expected = {
            "qa-sdet": "gemini-4-neon-high",
            "reviewer": "gemini-4-neon-high",
            "reviewer_light": "gemini-helium-high",
            "reviewer_strong": "gemini-4-neon-high",
        }
        for role, model in expected.items():
            with self.subTest(role=role):
                rc, result = self._pick(role, "--avoid-family", "grok", claude="blocked")
                sel = result["selected"]
                self.assertEqual((rc, sel["provider"], sel["model"]), (0, "antigravity", model))
                self.assertFalse(sel["model"].startswith("claude-"))
                self.assertEqual([c for c in result["candidates"] if ug.is_agy_claude(c)], [])

    def test_grok_builder_with_all_eligible_providers_blocked_fails_closed_exit_3(self):
        for role in ("qa-sdet", "reviewer", "reviewer_light", "reviewer_strong"):
            with self.subTest(role=role):
                rc, result = self._pick(role, "--avoid-family", "grok", claude="blocked", agy="blocked")
                self.assertEqual((rc, result["queue"], result["selected"]), (3, True, None))

    def test_gemini_builder_reviewer_strong_skips_grok_and_uses_agy_claude_when_claude_blocked(self):
        rc, result = self._pick("reviewer_strong", "--avoid-family", "gemini", claude="blocked", grok_live=0)
        sel = result["selected"]
        self.assertEqual((rc, sel["provider"], sel["model"]), (0, "antigravity", "claude-opus-5-5-high"))
        self.assertNotIn("grok", [c["provider"] for c in result["candidates"]])

    def test_gemini_builder_reviewer_strong_falls_back_to_agy_claude_when_claude_unavailable(self):
        # 1. Grok busy (2 live workers)
        rc, result = self._pick("reviewer_strong", "--avoid-family", "gemini", claude="blocked", grok_live=2)
        sel = result["selected"]
        self.assertEqual((rc, sel["provider"], sel["model"]), (0, "antigravity", "claude-opus-5-5-high"))

        # 2. No grok CLI on this host
        rc, result = self._pick("reviewer_strong", "--avoid-family", "gemini", claude="blocked", grok_live=0,
                                grok_cli=False)
        sel = result["selected"]
        self.assertEqual((rc, sel["provider"], sel["model"]), (0, "antigravity", "claude-opus-5-5-high"))

        # 3. Direct Claude and agy Claude both exhausted -> exit 3
        rc, result = self._pick("reviewer_strong", "--avoid-family", "gemini", claude="blocked", agy="blocked",
                                grok_live=2)
        self.assertEqual((rc, result["queue"], result["selected"]), (3, True, None))

    def test_reviewer_strong_custom_preset_omits_grok_and_uses_agy_claude(self):
        path = os.path.join(self.tmp, "custom-presets.json")
        with open(path, "w") as handle:
            json.dump({"roles": {"reviewer_strong": {"tier": "strong", "chain": [
                {"provider": "claude", "model": "fable", "effort": "high"},
                {"provider": "antigravity", "model": "gemini-4-neon-high"},
            ]}}}, handle)
        rc_agy, res_agy = self._pick("reviewer_strong", "--avoid-family", "gemini", claude="blocked",
                                     grok_live=0, presets_path=path)
        self.assertEqual((rc_agy, res_agy["selected"]["provider"], res_agy["selected"]["model"]),
                         (0, "antigravity", "claude-opus-5-5-high"))
        self.assertNotIn("grok", [c["provider"] for c in res_agy["candidates"]])

    def test_agy_claude_never_offered_when_non_claude_agy_or_claude_cli_available(self):
        cases = (
            ("non_claude_agy_first", "custom-role", [
                {"provider": "antigravity", "model": "claude-opus-5-5-high"},
                {"provider": "antigravity", "model": "gemini-4-neon-high"},
            ], {"claude": "blocked", "grok_live": 2}, ("antigravity", "gemini-4-neon-high")),
            ("builder_low_pace_gemini_still_beats_agy_claude", "fullstack-dev", [
                {"provider": "antigravity", "model": "claude-opus-5-5-high"},
                {"provider": "antigravity", "model": "gemini-helium-high"},
            ], {"claude": "blocked", "grok_live": 2,
                "pace_by_model": {"gemini-helium-high": 1.0, "claude-opus-5-5-high": 50.0}},
             ("antigravity", "gemini-helium-high")),
            ("direct_claude_beats_agy_claude", "custom-role", [
                {"provider": "antigravity", "model": "claude-opus-5-5-high"},
                {"provider": "claude", "model": "sonnet"},
            ], {"claude": "allowed", "grok_live": 2}, ("claude", "sonnet")),
            ("verifier_without_avoid_gemini_prefers_gemini", "reviewer", [
                {"provider": "antigravity", "model": "claude-opus-5-5-high"},
                {"provider": "antigravity", "model": "gemini-4-neon-high"},
            ], {"claude": "blocked", "grok_live": 2}, ("antigravity", "gemini-4-neon-high")),
        )
        for name, role, chain, env_kw, expected in cases:
            with self.subTest(name=name):
                path = os.path.join(self.tmp, f"{name}.json")
                tier = "workhorse" if role == "fullstack-dev" else "strong"
                with open(path, "w") as handle:
                    json.dump({"roles": {role: {"tier": tier, "chain": chain}}}, handle)
                rc, result = self._pick(role, presets_path=path, **env_kw)
                sel = result["selected"]
                self.assertEqual((rc, sel["provider"], sel["model"]), (0, *expected))
                agy_claude = [c for c in result["candidates"] if ug.is_agy_claude(c)]
                self.assertTrue(agy_claude)
                self.assertTrue(all(not c["eligible"] for c in agy_claude))

    def test_committed_config_refuses_pick_with_exit_3_when_claude_and_agy_blocked(self):
        cfg_path = os.path.join(os.path.dirname(ug.__file__), "usage-gate.config.json")
        now = ug.datetime(2026, 12, 26, 12, 0).timestamp()
        reading = {"pct": 99, "resets_at": now + 86400, "observed_at": now}
        agy = {"gemini-pro": reading, "gemini-flash": reading, "claude": reading}
        with mock.patch.object(ug, "CONFIG", cfg_path), \
                mock.patch.object(ug, "active_pause", real_active_pause), \
                mock.patch.object(ug, "STATE", self.tmp), \
                mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": BuilderCursorRoute.PRESETS,
                                             "USAGE_GATE_PROJECT_PRESETS": ""}), \
                mock.patch.dict(ug.READERS, {"claude": lambda: reading, "antigravity": lambda: agy}), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=now):
            for argv in (
                ["pick", "--role", "fullstack-dev", "--json"],
                ["pick", "--role", "fullstack-dev", "--bounded", "--json"],
                ["pick", "--role", "fullstack-dev-small", "--bounded", "--json"],
                ["pick", "--role", "qa-sdet", "--avoid-family", "claude", "--no-ui", "--json"],
                ["pick", "--role", "reviewer", "--avoid-family", "claude", "--no-ui", "--json"],
                ["pick", "--role", "release-manager", "--json"],
                ["check", "--provider", "grok"],
            ):
                with self.subTest(argv=argv), contextlib.redirect_stdout(io.StringIO()) as out, \
                        contextlib.redirect_stderr(io.StringIO()):
                    rc = ug.main(argv)
                self.assertEqual(rc, 3)
                payload = json.loads(out.getvalue())
                if argv[0] == "pick":
                    self.assertTrue(payload["queue"])
                    self.assertIsNone(payload["selected"])
                else:
                    self.assertEqual(payload["verdict"], "blocked")
                    self.assertIn("paused until", payload["reason"])



class KeychainFirst2843(unittest.TestCase):
    """macOS Keychain is tried before .credentials.json (#2843)."""

    def _credentials_file(self, tmp, token="file-token"):
        """Write a credentials file at $HOME/.claude/.credentials.json."""
        dot_claude = os.path.join(tmp, ".claude")
        os.makedirs(dot_claude, exist_ok=True)
        path = os.path.join(dot_claude, ".credentials.json")
        t = int(time.time() * 1000) + 3_600_000
        with open(path, "w") as f:
            json.dump({"claudeAiOauth": {"accessToken": token, "expiresAt": t}}, f)
        return path

    def test_keychain_wins_over_file_on_darwin(self):
        with tempfile.TemporaryDirectory() as tmp:
            self._credentials_file(tmp)
            t = int(time.time() * 1000) + 3_600_000
            kc = {"claudeAiOauth": {"accessToken": "keychain-token", "expiresAt": t}}
            with mock.patch.object(ug.sys, "platform", "darwin"), \
                    mock.patch.object(ug.subprocess, "run") as mock_run, \
                    mock.patch.object(ug, "HOME", tmp):
                mock_run.return_value = mock.Mock(returncode=0, stdout=json.dumps(kc))
                result = ug.claude_credentials()
        self.assertEqual(result["claudeAiOauth"]["accessToken"], "keychain-token")

    def test_locked_keychain_falls_back_to_file(self):
        import subprocess as _sp
        with tempfile.TemporaryDirectory() as tmp:
            self._credentials_file(tmp)
            with mock.patch.object(ug.sys, "platform", "darwin"), \
                    mock.patch.object(ug.subprocess, "run") as mock_run, \
                    mock.patch.object(ug, "HOME", tmp):
                mock_run.side_effect = _sp.CalledProcessError(44, "security")
                result = ug.claude_credentials()
        self.assertEqual(result["claudeAiOauth"]["accessToken"], "file-token")

    def test_unavailable_keychain_falls_back_to_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            self._credentials_file(tmp)
            with mock.patch.object(ug.sys, "platform", "darwin"), \
                    mock.patch.object(ug.subprocess, "run") as mock_run, \
                    mock.patch.object(ug, "HOME", tmp):
                mock_run.side_effect = OSError("no security binary")
                result = ug.claude_credentials()
        self.assertEqual(result["claudeAiOauth"]["accessToken"], "file-token")

    def test_non_darwin_uses_file_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            self._credentials_file(tmp)
            with mock.patch.object(ug.sys, "platform", "linux"), \
                    mock.patch.object(ug.subprocess, "run") as mock_run, \
                    mock.patch.object(ug, "HOME", tmp):
                result = ug.claude_credentials()
            mock_run.assert_not_called()
        self.assertEqual(result["claudeAiOauth"]["accessToken"], "file-token")

    def test_read_claude_json_returns_org_uuid_and_email(self):
        with tempfile.TemporaryDirectory() as tmp:
            with open(os.path.join(tmp, ".claude.json"), "w") as f:
                json.dump({"oauthAccount": {"organizationUuid": "org-abc",
                                            "emailAddress": "user@example.org"}}, f)
            with mock.patch.object(ug, "HOME", tmp):
                result = ug.read_claude_json()
        self.assertEqual(result["org_uuid"], "org-abc")
        self.assertEqual(result["email"], "user@example.org")

    def test_read_claude_json_missing_file_returns_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(ug, "HOME", tmp):
                result = ug.read_claude_json()
        self.assertEqual(result, {})

    def test_keychain_json_that_is_not_an_object_falls_through_to_file(self):
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(home + "/.claude")
            with open(home + "/.claude/.credentials.json", "w") as f:
                json.dump({"claudeAiOauth": {"accessToken": "from-file"}}, f)
            for stdout in ("[1]", '"x"', "7", "null"):
                with self.subTest(stdout=stdout), mock.patch.object(ug, "HOME", home), \
                        mock.patch.object(ug.sys, "platform", "darwin"), \
                        mock.patch.object(ug.subprocess, "run", return_value=mock.Mock(stdout=stdout)):
                    creds = ug.claude_credentials()
                self.assertEqual(creds["claudeAiOauth"]["accessToken"], "from-file")


class SameOrgPeerFallback2843(unittest.TestCase):
    """Same-org peer reuse when remote SSH fails (#2843)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.old_state = ug.STATE
        ug.STATE = self.tmp

    def tearDown(self):
        ug.STATE = self.old_state
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _write_host_cache(self, host, pct, resets_at, org_uuid=None,
                          observed_at=None, account_mismatch=False):
        host_dir = os.path.join(self.tmp, "hosts", host)
        os.makedirs(host_dir, exist_ok=True)
        body = {"_written_at": int(observed_at if observed_at is not None else NOW),
                "seven_day": {"used_percentage": pct, "resets_at": resets_at}}
        if org_uuid:
            body["org_uuid"] = org_uuid
        if account_mismatch:
            body["account_mismatch"] = True
        with open(os.path.join(host_dir, "claude-rate-limits.json"), "w") as f:
            json.dump(body, f)

    def test_peer_reuse_on_ssh_failure(self):
        # failed-host cache is STALE so SSH is attempted; SSH fails; peer-host has same org
        self._write_host_cache("failed-host", 50.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 2000)
        self._write_host_cache("peer-host", 40.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 100)
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(None, "ssh failed")), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)):
            result = ug.remote_claude_result("failed-host", None, 95.0, NOW)
        self.assertIn("same-org-peer:peer-host", result.get("source", ""))
        self.assertIn(result["verdict"], ("allowed", "blocked"))

    def test_different_org_not_reused(self):
        self._write_host_cache("failed-host", 50.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 2000)
        self._write_host_cache("other-host", 40.0, FUT, org_uuid="org-y",
                               observed_at=NOW - 100)
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(None, "ssh failed")), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)):
            result = ug.remote_claude_result("failed-host", None, 95.0, NOW)
        self.assertEqual(result["verdict"], "unknown")
        self.assertNotIn("same-org-peer", result.get("source", ""))

    def test_disagreeing_peers_not_reused(self):
        self._write_host_cache("failed-host", 50.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 2000)
        self._write_host_cache("peer-a", 40.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 100)
        self._write_host_cache("peer-b", 40.0, FUT + 7200, org_uuid="org-x",
                               observed_at=NOW - 100)
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(None, "ssh failed")), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)):
            result = ug.remote_claude_result("failed-host", None, 95.0, NOW)
        self.assertEqual(result["verdict"], "unknown")

    def test_mismatch_flagged_peer_not_reused(self):
        self._write_host_cache("failed-host", 50.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 2000)
        self._write_host_cache("bad-peer", 40.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 100, account_mismatch=True)
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(None, "ssh failed")), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)):
            result = ug.remote_claude_result("failed-host", None, 95.0, NOW)
        self.assertEqual(result["verdict"], "unknown")

    def test_non_authoritative_payload_triggers_peer_fallback(self):
        # SSH succeeds but returns unknown verdict (locked keychain over SSH)
        self._write_host_cache("failed-host", 50.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 2000)
        self._write_host_cache("peer-host", 40.0, FUT, org_uuid="org-x",
                               observed_at=NOW - 100)
        unknown_payload = {"verdict": "unknown",
                           "reason": "refresh failed: CalledProcessError",
                           "org_uuid": "org-x", "source": "...", "reading_age_min": None}
        with mock.patch.object(ug, "fetch_remote_claude",
                               return_value=(unknown_payload, None)), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)):
            result = ug.remote_claude_result("failed-host", None, 95.0, NOW)
        self.assertIn("same-org-peer:peer-host", result.get("source", ""))

    def _remote(self, payload, failure=None, host="failed-host"):
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(payload, failure)), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)):
            return ug.remote_claude_result(host, None, 95.0, NOW)

    def test_reported_org_finds_a_peer_without_a_coordinator_cache(self):
        self._write_host_cache("peer-host", 40.0, FUT, org_uuid="org-x", observed_at=NOW - 100)
        result = self._remote({"verdict": "unknown", "reason": "locked", "org_uuid": "org-x"})
        self.assertEqual((result["verdict"], result["source"]), ("allowed", "same-org-peer:peer-host"))

    def test_reported_org_wins_over_the_cached_one(self):
        self._write_host_cache("failed-host", 50.0, FUT, org_uuid="org-old", observed_at=NOW - 2000)
        self._write_host_cache("old-peer", 10.0, FUT, org_uuid="org-old", observed_at=NOW - 100)
        self._write_host_cache("new-peer", 40.0, FUT, org_uuid="org-x", observed_at=NOW - 100)
        result = self._remote({"verdict": "unknown", "reason": "locked", "org_uuid": "org-x"})
        self.assertEqual(result["source"], "same-org-peer:new-peer")

    def test_run_reports_org_uuid_without_a_reading(self):
        def boom(provider):
            raise ValueError("locked")
        for carried in ((None, None, False), ({**D(30.0), "observed_at": NOW - 3000}, 50.0, True)):
            with self.subTest(carried=carried[2]), \
                    mock.patch.dict(ug.READERS, {"claude": lambda: None}), \
                    mock.patch.object(ug, "refresh_reading", boom), \
                    mock.patch.object(ug, "last_good", return_value=carried), \
                    mock.patch.object(ug, "claude_switch", return_value=None), \
                    mock.patch.object(ug, "claude_combined", return_value=None), \
                    mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
                    mock.patch.object(ug, "read_claude_json", return_value={"org_uuid": "org-x"}):
                result = ug.run("claude", None, 95.0, now=NOW)
            self.assertEqual(result["verdict"], "allowed" if carried[2] else "unknown")
            self.assertEqual(result["org_uuid"], "org-x")

    CARRIED = {"verdict": "allowed", "carried": True, "weekly_used": 30.0, "resets_at": FUT,
               "org_uuid": "org-x", "reading_age_min": 50.0}

    def test_carried_reading_kept_without_a_fresh_peer(self):
        self._write_host_cache("stale-peer", 40.0, FUT, org_uuid="org-x", observed_at=NOW - 2000)
        result = self._remote(self.CARRIED)
        self.assertEqual((result["verdict"], result["host"]), ("allowed", "failed-host"))
        self.assertTrue(result["carried"])
        self.assertFalse(os.path.exists(ug.remote_claude_path("failed-host")))  # never cached as fresh

    def test_fresh_peer_beats_a_carried_reading(self):
        self._write_host_cache("peer-host", 40.0, FUT, org_uuid="org-x", observed_at=NOW - 100)
        self.assertEqual(self._remote(self.CARRIED)["source"], "same-org-peer:peer-host")

    def test_malformed_caches_are_skipped(self):
        week = {"used_percentage": 40.0, "resets_at": FUT}
        good = {"_written_at": NOW - 100, "org_uuid": "org-x"}
        bad = [[], "x", 7, {**good}, {**good, "seven_day": None}, {**good, "seven_day": []},
               {**good, "seven_day": {"resets_at": FUT}},
               {**good, "seven_day": {**week, "used_percentage": "n/a"}},
               {**good, "seven_day": week, "_written_at": "garbage"},
               {**good, "seven_day": week, "_written_at": {}}]
        paths = [os.path.join(self.tmp, "claude-rate-limits.json"), ug.remote_claude_path("bad-peer"),
                 ug.remote_claude_path("failed-host")]
        os.makedirs(os.path.dirname(paths[1]))
        os.makedirs(os.path.dirname(paths[2]))
        unknown = {"verdict": "unknown", "reason": "locked", "org_uuid": "org-x"}
        for body in bad:
            with self.subTest(body=body):
                for path in paths:
                    with open(path, "w") as f:
                        json.dump(body, f)
                self.assertEqual(self._remote(unknown)["verdict"], "unknown")
                ug._check_org_mismatch(FUT + 9 * 3600, "org-x", NOW)  # must not raise
                self._write_host_cache("good-peer", 40.0, FUT, org_uuid="org-x", observed_at=NOW - 100)
                self.assertEqual(self._remote(unknown)["source"], "same-org-peer:good-peer")
                shutil.rmtree(os.path.join(self.tmp, "hosts", "good-peer"))

    def test_iso_resets_at_peer_is_evaluated(self):
        iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(FUT))
        self._write_host_cache("peer-host", 40.0, iso, org_uuid="org-x", observed_at=NOW - 100)
        result = self._remote({"verdict": "unknown", "reason": "locked", "org_uuid": "org-x"})
        self.assertEqual(result["verdict"], "allowed")
        self.assertAlmostEqual(result["resets_at"], FUT, delta=1)

    def test_freshest_peer_wins(self):
        self._write_host_cache("a-older", 10.0, FUT, org_uuid="org-x", observed_at=NOW - 600)
        self._write_host_cache("b-newer", 40.0, FUT, org_uuid="org-x", observed_at=NOW - 60)
        result = self._remote({"verdict": "unknown", "reason": "locked", "org_uuid": "org-x"})
        self.assertEqual(result["source"], "same-org-peer:b-newer")

    def test_gate_copied_without_its_helper_still_answers(self):
        self._write_host_cache("peer-host", 40.0, FUT, org_uuid="org-x", observed_at=NOW - 100)
        err = io.StringIO()
        with mock.patch.dict(sys.modules, {"usage_gate_peers": None}), contextlib.redirect_stderr(err):
            self.assertEqual(self._remote({"verdict": "unknown", "org_uuid": "org-x"})["verdict"], "unknown")
            self.assertEqual(self._remote(self.CARRIED)["verdict"], "allowed")
        self.assertIn("usage_gate_peers.py is missing", err.getvalue())


class AccountMismatch2843(unittest.TestCase):
    """account_mismatch flagged when resets_at differs from same-org peers (#2843)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.old_state = ug.STATE
        ug.STATE = self.tmp

    def tearDown(self):
        ug.STATE = self.old_state
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _write_peer(self, host, resets_at, org_uuid="org-x", observed_at=None):
        host_dir = os.path.join(self.tmp, "hosts", host)
        os.makedirs(host_dir, exist_ok=True)
        body = {"_written_at": int(observed_at if observed_at is not None else NOW),
                "seven_day": {"used_percentage": 30.0, "resets_at": resets_at},
                "org_uuid": org_uuid}
        with open(os.path.join(host_dir, "claude-rate-limits.json"), "w") as f:
            json.dump(body, f)

    def test_mismatch_detected_when_resets_at_differs_from_peer(self):
        peer_resets = FUT + 10 * 3600
        self._write_peer("good-peer", peer_resets)
        hint = ug._check_org_mismatch(FUT, "org-x", NOW)
        self.assertIsNotNone(hint)
        self.assertIn("good-peer", hint)

    def test_no_mismatch_within_jitter_threshold(self):
        peer_resets = FUT + 1800
        self._write_peer("jitter-peer", peer_resets)
        hint = ug._check_org_mismatch(FUT, "org-x", NOW)
        self.assertIsNone(hint)

    def test_different_org_peer_ignored(self):
        self._write_peer("other-org", FUT + 10 * 3600, org_uuid="org-y")
        hint = ug._check_org_mismatch(FUT, "org-x", NOW)
        self.assertIsNone(hint)

    def test_stale_peer_ignored(self):
        self._write_peer("stale-peer", FUT + 5 * 3600, observed_at=NOW - 3 * 3600)
        hint = ug._check_org_mismatch(FUT, "org-x", NOW)
        self.assertIsNone(hint)

    def _write_local(self, resets_at, observed_at=NOW):
        with open(os.path.join(self.tmp, "claude-rate-limits.json"), "w") as f:
            json.dump({"_written_at": observed_at, "org_uuid": "org-x",
                       "seven_day": {"used_percentage": 30.0, "resets_at": resets_at}}, f)

    def test_local_run_is_not_compared_with_its_own_older_reading(self):
        os.makedirs(os.path.join(self.tmp, "hosts"))
        self._write_local(FUT + 10 * 3600, observed_at=NOW - 3600)
        reading = {**D(30.0), "observed_at": NOW, "org_uuid": "org-x"}
        with mock.patch.dict(ug.READERS, {"claude": lambda: reading}), \
                mock.patch.object(ug, "claude_switch", return_value=None), \
                mock.patch.object(ug, "claude_combined", return_value=None), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)):
            result = ug.run("claude", None, 95.0, now=NOW)
        self.assertEqual(result["org_uuid"], "org-x")
        self.assertNotIn("account_mismatch", result)

    def test_publish_is_not_compared_with_its_own_older_reading(self):
        os.makedirs(os.path.join(self.tmp, "hosts"))
        self._write_local(FUT + 10 * 3600, observed_at=NOW - 3600)
        reading = {**D(30.0), "observed_at": NOW, "org_uuid": "org-x"}
        with mock.patch.object(ug, "claude_reading", return_value=reading), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug.subprocess, "run", return_value=mock.Mock(returncode=0)):
            self.assertEqual(ug.publish(["somehost"]), 0)

    def test_remote_host_is_compared_with_local_when_hosts_dir_is_missing(self):
        self._write_local(FUT + 10 * 3600)
        payload = {"verdict": "allowed", "weekly_used": 30.0, "resets_at": FUT,
                   "org_uuid": "org-x", "reading_age_min": 0.5}
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(payload, None)):
            result = ug.remote_claude_result("first-host", 100, 99, NOW, per_worker=1)
        self.assertTrue(result.get("account_mismatch"))
        self.assertIn("peer local", result["account_mismatch_hint"])

    def test_future_or_unreadable_written_at_ignored(self):
        os.makedirs(os.path.join(self.tmp, "hosts"))
        for written_at in (NOW + 301, "garbage", None):
            with self.subTest(written_at=written_at):
                self._write_local(FUT + 10 * 3600, observed_at=written_at)
                self.assertIsNone(ug._check_org_mismatch(FUT, "org-x", NOW))

    def test_written_at_within_clock_skew_still_compared(self):
        self._write_local(FUT + 10 * 3600, observed_at=NOW + 300)
        self.assertIsNotNone(ug._check_org_mismatch(FUT, "org-x", NOW))

    def test_no_org_uuid_suppresses_mismatch(self):
        self._write_peer("peer", FUT + 5 * 3600)
        hint = ug._check_org_mismatch(FUT, None, NOW)
        self.assertIsNone(hint)

    def test_publish_skips_mismatch_reading(self):
        now_ts = time.time()
        mismatch_reading = {"pct": 100.0, "resets_at": now_ts + 86400,
                            "observed_at": now_ts, "account_mismatch": True}
        with mock.patch.object(ug, "claude_reading", return_value=mismatch_reading):
            rc = ug.publish(["somehost"])
        self.assertEqual(rc, 4)

    def test_org_uuid_included_in_peer_cache(self):
        """save_remote_claude_reading stores org_uuid in the JSON body."""
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(ug, "STATE", tmp):
                ug.save_remote_claude_reading(
                    "peer-box", 30.0, FUT, NOW - 60, org_uuid="org-x")
            path = os.path.join(tmp, "hosts", "peer-box", "claude-rate-limits.json")
            with open(path) as f:
                body = json.load(f)
        self.assertEqual(body.get("org_uuid"), "org-x")


class MismatchNotCached(unittest.TestCase):
    """Mismatch readings must NOT be cached before the mismatch check (#2843)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.old_state = ug.STATE
        ug.STATE = self.tmp

    def tearDown(self):
        ug.STATE = self.old_state
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _write_peer(self, host, resets_at, org_uuid="org-x"):
        host_dir = os.path.join(self.tmp, "hosts", host)
        os.makedirs(host_dir, exist_ok=True)
        body = {"_written_at": int(NOW), "org_uuid": org_uuid,
                "seven_day": {"used_percentage": 30.0, "resets_at": resets_at}}
        with open(os.path.join(host_dir, "claude-rate-limits.json"), "w") as f:
            json.dump(body, f)

    def test_mismatched_payload_not_written_to_cache(self):
        # peer disagrees on resets_at -> mismatch -> should NOT save to remote cache
        self._write_peer("peer-a", FUT + 10 * 3600)
        payload = {"verdict": "allowed", "weekly_used": 30.0,
                   "resets_at": FUT, "org_uuid": "org-x",
                   "reading_age_min": 0.5}
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(payload, None)):
            result = ug.remote_claude_result("test-host", 100, 99, NOW,
                                             per_worker=1, auto=False)
        # result must have account_mismatch
        self.assertTrue(result.get("account_mismatch"))
        # the cache for test-host must NOT exist (mismatch suppressed write)
        cache_path = os.path.join(self.tmp, "hosts", "test-host", "claude-rate-limits.json")
        self.assertFalse(os.path.exists(cache_path))

    def test_clean_payload_still_cached(self):
        # no peer mismatch -> cache should be written
        self._write_peer("peer-a", FUT + 60)  # within 3600s jitter
        payload = {"verdict": "allowed", "weekly_used": 30.0,
                   "resets_at": FUT, "org_uuid": "org-x",
                   "reading_age_min": 0.5}
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(payload, None)):
            result = ug.remote_claude_result("test-host2", 100, 99, NOW,
                                             per_worker=1, auto=False)
        self.assertFalse(result.get("account_mismatch"))
        cache_path = os.path.join(self.tmp, "hosts", "test-host2", "claude-rate-limits.json")
        self.assertTrue(os.path.exists(cache_path))

    def test_blocked_payload_written_to_cache(self):
        payload = {"verdict": "blocked", "reason": "weekly ceiling", "weekly_used": 100.0,
                   "resets_at": FUT, "org_uuid": "org-x", "reading_age_min": 0.5}
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(payload, None)):
            result = ug.remote_claude_result("host-a", 100, 99, NOW, per_worker=1, auto=False)
        self.assertEqual(result["verdict"], "blocked")
        cache_path = os.path.join(self.tmp, "hosts", "host-a", "claude-rate-limits.json")
        self.assertTrue(os.path.isfile(cache_path))
        with open(cache_path) as f:
            cached = json.load(f)
        self.assertEqual(cached["seven_day"]["used_percentage"], 100.0)

    def test_blocked_carried_mismatched_missing_pct_and_stale_not_cached(self):
        self._write_peer("peer-a", FUT + 10 * 3600)
        cases = [
            ("carried", {"verdict": "blocked", "carried": True, "weekly_used": 100.0,
                         "resets_at": FUT, "org_uuid": "org-y", "reading_age_min": 0.5}),
            ("peer_mismatch", {"verdict": "blocked", "weekly_used": 100.0,
                               "resets_at": FUT, "org_uuid": "org-x", "reading_age_min": 0.5}),
            ("flagged_mismatch", {"verdict": "blocked", "account_mismatch": True, "weekly_used": 100.0,
                                  "resets_at": FUT, "org_uuid": "org-y", "reading_age_min": 0.5}),
            ("missing_pct", {"verdict": "blocked", "resets_at": FUT,
                             "org_uuid": "org-y", "reading_age_min": 0.5}),
            ("stale_age", {"verdict": "blocked", "weekly_used": 100.0, "resets_at": FUT,
                           "org_uuid": "org-y", "reading_age_min": 16}),
            ("negative_age", {"verdict": "blocked", "weekly_used": 100.0, "resets_at": FUT,
                              "org_uuid": "org-y", "reading_age_min": -1}),
        ]
        for label, payload in cases:
            with self.subTest(case=label):
                host = f"blocked-{label}"
                with mock.patch.object(ug, "fetch_remote_claude", return_value=(payload, None)):
                    ug.remote_claude_result(host, 100, 99, NOW, per_worker=1, auto=False)
                cache_path = os.path.join(self.tmp, "hosts", host, "claude-rate-limits.json")
                self.assertFalse(os.path.exists(cache_path), label)


class PublishMismatchGuard(unittest.TestCase):
    """publish() must call _check_org_mismatch() to block split-brain writes (#2843)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.old_state = ug.STATE
        ug.STATE = self.tmp

    def tearDown(self):
        ug.STATE = self.old_state
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _write_peer(self, host, resets_at, org_uuid="org-x"):
        host_dir = os.path.join(self.tmp, "hosts", host)
        os.makedirs(host_dir, exist_ok=True)
        body = {"_written_at": int(time.time()), "org_uuid": org_uuid,
                "seven_day": {"used_percentage": 30.0, "resets_at": resets_at}}
        with open(os.path.join(host_dir, "claude-rate-limits.json"), "w") as f:
            json.dump(body, f)

    def _fresh_reading(self, resets_at):
        return {"pct": 30.0, "resets_at": resets_at, "observed_at": time.time(), "org_uuid": "org-x"}

    def test_publish_blocked_when_check_org_mismatch_fires(self):
        # peer disagrees on resets_at -> _check_org_mismatch returns a hint -> publish blocked
        fut = time.time() + 86400
        self._write_peer("peer-b", fut + 10 * 3600)
        reading = self._fresh_reading(fut)
        with mock.patch.object(ug, "claude_reading", return_value=reading):
            rc = ug.publish(["somehost"])
        self.assertEqual(rc, 4)

    def test_publish_allowed_when_no_mismatch(self):
        # peers agree -> publish proceeds (scp will fail but rc is 1 not 4)
        fut = time.time() + 86400
        self._write_peer("peer-c", fut + 60)
        reading = self._fresh_reading(fut)
        with mock.patch.object(ug, "claude_reading", return_value=reading), \
                mock.patch.object(ug.subprocess, "run", return_value=mock.Mock(returncode=0)):
            rc = ug.publish(["somehost"])
        self.assertNotEqual(rc, 4)


class ClaudeSubscriptionPools3197(unittest.TestCase):
    """#3197: dual-subscription org_uuid pool grouping, cooldowns, and fail-closed verdicts."""

    POOL_1 = "11111111-1111-1111-1111-111111111111"
    POOL_2 = "22222222-2222-2222-2222-222222222222"

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.old_state = ug.STATE
        ug.STATE = self.tmp
        self.addCleanup(setattr, ug, "STATE", self.old_state)
        self.pools_path = os.path.join(self.tmp, "claude-pool-cooldowns.json")
        self.env_patch = mock.patch.dict(os.environ, {"USAGE_GATE_CLAUDE_POOLS": self.pools_path})
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)

    def _write_host(self, host, pct, org_uuid, resets_at=FUT, observed_at=None):
        host_dir = os.path.join(self.tmp, "hosts", host)
        os.makedirs(host_dir, exist_ok=True)
        with open(os.path.join(host_dir, "claude-rate-limits.json"), "w", encoding="utf-8") as f:
            json.dump({
                "_written_at": int(NOW if observed_at is None else observed_at),
                "org_uuid": org_uuid,
                "seven_day": {"used_percentage": pct, "resets_at": resets_at},
            }, f)

    def test_groups_hosts_by_org_uuid_and_aggregates_freshest_headroom(self):
        # Pool 1: pool1-a (fresher 89% used -> 10% headroom), pool1-b (older 70%), pool1-c (stale 20%)
        self._write_host("pool1-a", 89.0, self.POOL_1, observed_at=NOW - 30)
        self._write_host("pool1-b", 70.0, self.POOL_1, observed_at=NOW - 300)
        self._write_host("pool1-c", 20.0, self.POOL_1, observed_at=NOW - 3000)
        # Pool 2: pool2-a (55% used -> 44% headroom), pool2-b (older 50%)
        self._write_host("pool2-a", 55.0, self.POOL_2, observed_at=NOW - 60)
        self._write_host("pool2-b", 50.0, self.POOL_2, observed_at=NOW - 180)
        with mock.patch.object(ug, "read_claude_json", return_value={}):
            report = ug.claude_subscription_pools(now=NOW, ceiling=99.0)
        self.assertIsNone(report["cooldown_error"])
        self.assertEqual(report["errors"], [])
        p1 = report["pools"][self.POOL_1]
        p2 = report["pools"][self.POOL_2]
        self.assertEqual(p1["hosts"], ["pool1-a", "pool1-b", "pool1-c"])
        self.assertEqual((p1["verdict"], p1["weekly_used"], p1["headroom"]), ("allowed", 89.0, 10.0))
        self.assertEqual(p2["hosts"], ["pool2-a", "pool2-b"])
        self.assertEqual((p2["verdict"], p2["weekly_used"], p2["headroom"]), ("allowed", 55.0, 44.0))
        self.assertEqual(report["host_pools"]["pool1-a"], self.POOL_1)
        self.assertEqual(report["host_pools"]["pool2-a"], self.POOL_2)

    def test_record_cooldown_parses_spend_and_usage_limits_without_storing_secrets(self):
        reset_iso = "2001-09-10T01:46:40Z"
        secret_text = (
            'Error: You reached your monthly spend limit. "resetsAt": "' + reset_iso + '" '
            'Authorization: Bearer sk-secret-token-1234567890abcdef'
        )
        rec = ug.record_claude_pool_cooldown(self.POOL_1, text=secret_text, now=NOW, source="probe")
        self.assertEqual(rec["reason"], "monthly spend limit")
        self.assertAlmostEqual(rec["until"], ug.epoch(reset_iso), delta=1)
        raw_file = open(self.pools_path, encoding="utf-8").read()
        self.assertNotIn("sk-secret-token", raw_file)
        self.assertNotIn("Bearer", raw_file)
        self.assertNotIn("Authorization", raw_file)
        self.assertEqual(os.stat(self.pools_path).st_mode & 0o777, 0o600)

        # Shorter cooldown never overrides an existing later one.
        kept = ug.record_claude_pool_cooldown(
            self.POOL_1, until=NOW + 60, reason="rate limit", now=NOW,
        )
        self.assertAlmostEqual(kept["until"], ug.epoch(reset_iso), delta=1)

        # usageLimitReached without resetsAt gets bounded default cooldown (3600s).
        rec2 = ug.record_claude_pool_cooldown(
            self.POOL_2, text="usageLimitReached token=supersecret123", now=NOW,
        )
        self.assertEqual(rec2["reason"], "usageLimitReached")
        self.assertAlmostEqual(rec2["until"], NOW + ug.CLAUDE_POOL_COOLDOWN_DEFAULT_SEC, delta=1)
        raw_file2 = open(self.pools_path, encoding="utf-8").read()
        self.assertNotIn("supersecret123", raw_file2)

        # Non-limit text without --until returns None and does not modify the file.
        self.assertIsNone(ug.record_claude_pool_cooldown(self.POOL_2, text="network reset by peer", now=NOW))

        # Secret-bearing explicit reason is sanitized to fallback label.
        rec3 = ug.record_claude_pool_cooldown(
            "org-sanitize-test", until=NOW + 7200, reason="Bearer sk-ant-api03-abcdef123456", now=NOW,
        )
        self.assertEqual(rec3["reason"], "pool cooldown")

    def test_pool_cooldown_blocks_only_that_pool_and_keeps_antigravity_allowed(self):
        self._write_host("pool1-a", 20.0, self.POOL_1, observed_at=NOW - 30)
        self._write_host("pool1-b", 20.0, self.POOL_1, observed_at=NOW - 30)
        self._write_host("pool2-a", 55.0, self.POOL_2, observed_at=NOW - 30)
        ug.record_claude_pool_cooldown(self.POOL_1, until=FUT, reason="monthly spend limit", now=NOW)
        agy_pools = {"gemini-pro": {"pct": 10.0, "resets_at": FUT, "observed_at": NOW}}
        with mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
                mock.patch.object(ug, "read_claude_json", return_value={}), \
                mock.patch.dict(ug.READERS, {"antigravity": lambda: agy_pools}):
            for h in ("pool1-a", "pool1-b"):
                res = ug.run("claude", None, 99.0, now=NOW, host=h)
                self.assertEqual(res["verdict"], "blocked")
                self.assertTrue(res["pool_blocked"])
                self.assertTrue(res["pool_cooldown"])
                self.assertEqual(res["org_uuid"], self.POOL_1)
                self.assertIn(self.POOL_1, res["reason"])
                self.assertIn("monthly spend limit", res["reason"])
                self.assertEqual(res["blocked_until"], FUT)

                # Non-Claude provider remains allowed on pool #1 hardware.
                agy_res = ug.run("antigravity", None, 90.0, now=NOW, model="gemini-4-neon-high", host=h)
                self.assertEqual(agy_res["verdict"], "allowed")

            # Pool #2 remains allowed for Claude.
            res2 = ug.run("claude", None, 99.0, now=NOW, host="pool2-a")
            self.assertEqual(res2["verdict"], "allowed")
            self.assertEqual(res2["org_uuid"], self.POOL_2)
            self.assertEqual(res2["headroom"], 44.0)

    def test_fresher_peer_above_ceiling_blocks_other_host_in_same_pool(self):
        self._write_host("pool1-a", 99.0, self.POOL_1, observed_at=NOW - 10)
        self._write_host("pool1-b", 40.0, self.POOL_1, observed_at=NOW - 120)
        self._write_host("pool2-a", 55.0, self.POOL_2, observed_at=NOW - 10)
        with mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
                mock.patch.object(ug, "read_claude_json", return_value={}):
            res_p1b = ug.run("claude", None, 99.0, now=NOW, host="pool1-b")
            self.assertEqual(res_p1b["verdict"], "blocked")
            self.assertTrue(res_p1b["pool_blocked"])
            self.assertEqual(res_p1b["org_uuid"], self.POOL_1)
            self.assertIn(self.POOL_1, res_p1b["reason"])
            self.assertEqual(res_p1b["blocked_until"], FUT)
            res_p2a = ug.run("claude", None, 99.0, now=NOW, host="pool2-a")
            self.assertEqual(res_p2a["verdict"], "allowed")

    def test_ssh_allowed_payload_still_blocked_when_org_pool_cooled_down(self):
        ug.record_claude_pool_cooldown(self.POOL_1, until=FUT, reason="monthly spend limit", now=NOW)
        payload = {"verdict": "allowed", "weekly_used": 10.0, "resets_at": FUT,
                   "org_uuid": self.POOL_1, "reading_age_min": 0.5}
        with mock.patch.object(ug, "fetch_remote_claude", return_value=(payload, None)):
            res = ug.remote_claude_result("pool1-b", None, 99.0, NOW)
        self.assertEqual(res["verdict"], "blocked")
        self.assertTrue(res["pool_cooldown"])
        self.assertEqual(res["org_uuid"], self.POOL_1)
        self.assertFalse(os.path.exists(ug.remote_claude_path("pool1-b")))

    def test_corrupt_pool_cooldown_file_fails_closed_for_claude_only(self):
        agy_pools = {"gemini-pro": {"pct": 10.0, "resets_at": FUT, "observed_at": NOW}}
        for body in (
            "{not valid json",
            "[]",
            json.dumps({"schema": 1, "pools": "bad"}),
            json.dumps({"schema": 1, "pools": {self.POOL_1: {"until": "not-a-date"}}}),
            json.dumps({"schema": 1, "pools": {self.POOL_1: {"until": True}}}),
        ):
            with self.subTest(body=body):
                with open(self.pools_path, "w", encoding="utf-8") as f:
                    f.write(body)
                with mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
                        mock.patch.dict(ug.READERS, {"antigravity": lambda: agy_pools}):
                    local_res = ug.run("claude", None, 99.0, now=NOW)
                    remote_res = ug.run("claude", None, 99.0, now=NOW, host="pool1-a")
                    agy_res = ug.run("antigravity", None, 90.0, now=NOW, model="gemini-4-neon-high", host="pool1-a")
                self.assertEqual(local_res["verdict"], "blocked")
                self.assertTrue(local_res["pool_cooldown_error"])
                self.assertEqual(remote_res["verdict"], "blocked")
                self.assertTrue(remote_res["pool_cooldown_error"])
                self.assertEqual(agy_res["verdict"], "allowed")
                with self.assertRaises(ValueError):
                    ug.record_claude_pool_cooldown(self.POOL_2, until=FUT, now=NOW)

    def test_corrupt_rate_limit_cache_reported_and_fails_closed(self):
        host_dir = os.path.join(self.tmp, "hosts", "pool1-a")
        os.makedirs(host_dir, exist_ok=True)
        with open(os.path.join(host_dir, "claude-rate-limits.json"), "w", encoding="utf-8") as f:
            f.write("{corrupt json")
        report = ug.claude_subscription_pools(now=NOW, ceiling=99.0)
        self.assertEqual(len(report["errors"]), 1)
        self.assertEqual(report["errors"][0]["host"], "pool1-a")
        with mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "fetch_remote_claude", return_value=(None, "ssh failed")):
            res = ug.run("claude", None, 99.0, now=NOW, host="pool1-a")
        self.assertEqual(res["verdict"], "unknown")
        self.assertIn("unreadable or invalid JSON", res["reason"])

    def test_cli_pools_and_pool_cooldown_exit_codes(self):
        real_now = time.time()
        self._write_host("pool1-a", 80.0, self.POOL_1, resets_at=real_now + 86400, observed_at=real_now)
        self._write_host("pool2-a", 55.0, self.POOL_2, resets_at=real_now + 86400, observed_at=real_now)
        buf = io.StringIO()
        with mock.patch.object(ug, "read_claude_json", return_value={}), contextlib.redirect_stdout(buf):
            rc = ug.main(["pools", "--json"])
        self.assertEqual(rc, 0)
        payload = json.loads(buf.getvalue())
        self.assertEqual(payload["pools"][self.POOL_2]["headroom"], 44.0)

        # Record cooldown for both pools via CLI and verify exit 3.
        with mock.patch.object(sys, "stdin", io.StringIO("monthly spend limit")), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ug.main(["pool-cooldown", "--org-uuid", self.POOL_1, "--from-stdin"]), 0)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ug.main([
                "pool-cooldown", "--org-uuid", self.POOL_2, "--until", str(int(time.time() + 3600)),
                "--reason", "usageLimitReached",
            ]), 0)
        buf2 = io.StringIO()
        with mock.patch.object(ug, "read_claude_json", return_value={}), contextlib.redirect_stdout(buf2):
            rc2 = ug.main(["pools", "--json"])
        self.assertEqual(rc2, 3)
        p_after = json.loads(buf2.getvalue())["pools"]
        self.assertEqual(p_after[self.POOL_1]["verdict"], "blocked")
        self.assertEqual(p_after[self.POOL_2]["verdict"], "blocked")


class DemoteFableRouting3216(unittest.TestCase):
    """#3216 (owner 2026-12-29): demote claude/fable from default #1 on architect-pm, qa-sdet and reviewer_strong,
    and align .orca/presets.json with post-#3106/#3055 routing."""

    PRESETS = BuilderCursorRoute.PRESETS

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.runtime_pauses = os.path.join(self.tmp, "runtime-pauses.json")
        self.fleet_pauses = os.path.join(self.tmp, "fleet-pauses.json")
        self.pools_path = os.path.join(self.tmp, "pools.json")

    def _run_pick(self, argv, *, claude_pct=40.0, agy_pct=15.0, agy_claude_pct=15.0, pauses=None, presets=None):
        now = ug.datetime(2026, 12, 29, 15, 0).timestamp()
        if pauses is not None:
            with open(self.runtime_pauses, "w", encoding="utf-8") as handle:
                json.dump({"schema": 1, "pauses": pauses}, handle)
        elif os.path.exists(self.runtime_pauses):
            os.unlink(self.runtime_pauses)
        claude_r = {"pct": claude_pct, "resets_at": now + 86400, "observed_at": now}
        agy_r = {
            "gemini-pro": {"pct": agy_pct, "resets_at": now + 86400, "observed_at": now},
            "gemini-flash": {"pct": agy_pct, "resets_at": now + 86400, "observed_at": now},
            "claude": {"pct": agy_claude_pct, "resets_at": now + 86400, "observed_at": now},
        }
        env = {
            "USAGE_GATE_PRESETS": presets or self.PRESETS,
            "USAGE_GATE_PROJECT_PRESETS": "",
            "USAGE_GATE_RUNTIME_PAUSES": self.runtime_pauses,
            "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses,
            "USAGE_GATE_CLAUDE_POOLS": self.pools_path,
            "USAGE_GATE_ORCA": "false",
            "USAGE_GATE_SSH": "",
            "HOST_TELEMETRY_FILE": os.path.join(self.tmp, "no-telemetry.json"),
            "FLEET_PULL_CONFIG": "/nonexistent",
        }
        buf = io.StringIO()
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "STATE", self.tmp), \
                mock.patch.object(ug, "active_pause", real_active_pause), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=None), \
                mock.patch.object(ug, "claude_switch", return_value=None), \
                mock.patch.object(ug, "read_claude_json", return_value={}), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "time", return_value=now), \
                mock.patch.dict(ug.READERS, {"claude": lambda: dict(claude_r), "antigravity": lambda: dict(agy_r)}), \
                contextlib.redirect_stdout(buf), contextlib.redirect_stderr(io.StringIO()):
            rc = ug.main(["pick", "--json", *argv])
        return rc, json.loads(buf.getvalue())

    def test_architect_pm_routine_walks_neon_then_opus_never_fable(self):
        rc, res = self._run_pick(["--role", "architect-pm"])
        self.assertEqual(rc, 0)
        self.assertEqual([(c["provider"], c["model"], c.get("effort")) for c in res["candidates"]],
                         [("antigravity", "gemini-4-neon-high", None), ("claude", "opus", "high")])
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"]),
                         ("antigravity", "gemini-4-neon-high"))
        self.assertNotIn("fable", [c["model"] for c in res["candidates"]])

        # When Antigravity is blocked, falls back to Claude Opus high (never Fable).
        rc_fb, res_fb = self._run_pick(["--role", "architect-pm"], agy_pct=96.0)
        self.assertEqual(rc_fb, 0)
        self.assertEqual((res_fb["selected"]["provider"], res_fb["selected"]["model"], res_fb["selected"].get("effort")),
                         ("claude", "opus", "high"))

        # Even a stale preset listing Fable before Opus cannot put Fable on architect-pm.
        stale = os.path.join(self.tmp, "stale-presets.json")
        with open(stale, "w", encoding="utf-8") as handle:
            json.dump({"roles": {"architect-pm": {"tier": "strong", "chain": [
                {"provider": "claude", "model": "fable", "effort": "high"},
                {"provider": "claude", "model": "opus", "effort": "high"},
                {"provider": "antigravity", "model": "gemini-4-neon-high"},
            ]}}}, handle)
        rc_s, res_s = self._run_pick(["--role", "architect-pm"], presets=stale)
        self.assertEqual(rc_s, 0)
        self.assertEqual([(c["provider"], c["model"]) for c in res_s["candidates"]],
                         [("antigravity", "gemini-4-neon-high"), ("claude", "opus")])

    def test_architect_pm_tier_strong_walks_opus_then_neon_never_fable(self):
        rc, res = self._run_pick(["--role", "architect-pm", "--tier", "strong"])
        self.assertEqual(rc, 0)
        self.assertEqual([(c["provider"], c["model"], c.get("effort")) for c in res["candidates"]],
                         [("claude", "opus", "high"), ("antigravity", "gemini-4-neon-high", None)])
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"], res["selected"].get("effort")),
                         ("claude", "opus", "high"))
        self.assertNotIn("fable", [c["model"] for c in res["candidates"]])

        # When Claude Opus is blocked/paused, falls back to Antigravity Neon high.
        rc_fb, res_fb = self._run_pick(["--role", "architect-pm", "--tier", "strong"], claude_pct=99.0)
        self.assertEqual(rc_fb, 0)
        self.assertEqual((res_fb["selected"]["provider"], res_fb["selected"]["model"]),
                         ("antigravity", "gemini-4-neon-high"))

    def test_qa_sdet_and_reviewer_strong_put_opus_ahead_of_fable_by_default_and_escalate_on_sensitive(self):
        for role in ("qa-sdet", "reviewer_strong"):
            with self.subTest(role=role):
                # Default (no avoid, gemini author, grok author): Opus high first, then Fable high.
                for extra in ((), ("--avoid-family", "gemini"), ("--avoid-family", "grok")):
                    rc, res = self._run_pick(["--role", role, *extra])
                    self.assertEqual(rc, 0)
                    self.assertEqual((res["selected"]["provider"], res["selected"]["model"], res["selected"].get("effort")),
                                     ("claude", "opus", "high"))
                    claude_models = [c["model"] for c in res["candidates"] if c["provider"] == "claude"]
                    self.assertEqual(claude_models, ["opus", "fable"])

                # Claude author still gets Antigravity Neon high first.
                rc_c, res_c = self._run_pick(["--role", role, "--avoid-family", "claude"])
                self.assertEqual(rc_c, 0)
                self.assertEqual((res_c["selected"]["provider"], res_c["selected"]["model"]),
                                 ("antigravity", "gemini-4-neon-high"))

                # Explicit --sensitive escalates Fable high ahead of Opus high for non-Claude authors.
                rc_s, res_s = self._run_pick(["--role", role, "--avoid-family", "gemini", "--sensitive"])
                self.assertEqual(rc_s, 0)
                self.assertEqual((res_s["selected"]["provider"], res_s["selected"]["model"], res_s["selected"].get("effort")),
                                 ("claude", "fable", "high"))
                # Claude author with --sensitive still gets cross-family Antigravity Neon high first.
                rc_sc, res_sc = self._run_pick(["--role", role, "--avoid-family", "claude", "--sensitive"])
                self.assertEqual(rc_sc, 0)
                self.assertEqual((res_sc["selected"]["provider"], res_sc["selected"]["model"]),
                                 ("antigravity", "gemini-4-neon-high"))

    def test_negative_path_fails_closed_when_gemini_and_opus_blocked_or_paused_never_paused_fable_or_grok(self):
        pauses = [
            {"provider": "claude/opus", "until": "2027-01-04T03:00:00+08:00", "reason": "opus paused"},
            {"provider": "claude/fable", "until": "2027-01-04T03:00:00+08:00", "reason": "fable paused"},
            {"provider": "antigravity/gemini-pro", "until": "2027-01-04T03:00:00+08:00", "reason": "gemini paused"},
            {"provider": "antigravity/claude", "until": "2027-01-04T03:00:00+08:00", "reason": "agy claude paused"},
        ]
        for argv in (
            ["--role", "architect-pm"],
            ["--role", "architect-pm", "--tier", "strong"],
            ["--role", "qa-sdet"],
            ["--role", "qa-sdet", "--avoid-family", "gemini"],
            ["--role", "reviewer_strong"],
            ["--role", "reviewer_strong", "--avoid-family", "gemini"],
        ):
            with self.subTest(argv=argv):
                rc, res = self._run_pick(argv, pauses=pauses)
                self.assertEqual((rc, res["queue"], res["selected"]), (3, True, None))
                self.assertNotIn("grok", [c["provider"] for c in res["candidates"]])
                fable_rows = [c for c in res["candidates"] if c["provider"] == "claude" and c["model"] == "fable"]
                for row in fable_rows:
                    self.assertEqual(row["verdict"], "blocked")

        # Even if claude/fable is NOT paused, architect-pm and architect-pm --tier strong still fail closed
        # when Antigravity Gemini and Claude Opus are paused/blocked (never falling back to fable or grok).
        no_fable_pause = [
            {"provider": "claude/opus", "until": "2027-01-04T03:00:00+08:00", "reason": "opus paused"},
            {"provider": "antigravity/gemini-pro", "until": "2027-01-04T03:00:00+08:00", "reason": "gemini paused"},
        ]
        for argv in (["--role", "architect-pm"], ["--role", "architect-pm", "--tier", "strong"]):
            with self.subTest(no_fable_pause=argv):
                rc, res = self._run_pick(argv, pauses=no_fable_pause)
                self.assertEqual((rc, res["queue"], res["selected"]), (3, True, None))
                self.assertNotIn("fable", [c["model"] for c in res["candidates"]])
                self.assertNotIn("grok", [c["provider"] for c in res["candidates"]])


class SupportCsmNeon3240(unittest.TestCase):
    """#3240 (owner 2026-12-29): support-csm walks Antigravity gemini-4-neon-high, then Claude sonnet
    medium, then queue (exit 3), never Grok. Other helium roles stay on gemini-helium-high."""

    PRESETS = BuilderCursorRoute.PRESETS

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def _run_pick(self, argv, blocked=(), presets=None):
        def fake_run(provider, *_args, **_kwargs):
            is_blocked = provider in blocked
            return {"provider": provider, "verdict": "blocked" if is_blocked else "allowed",
                    "ceiling": 95, "weekly_used": 96 if is_blocked else 10, "reserve": 0,
                    "blocked_until": FUT if is_blocked else None}

        env = {"USAGE_GATE_PRESETS": presets or self.PRESETS, "USAGE_GATE_PROJECT_PRESETS": ""}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "run", side_effect=fake_run), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            rc = ug.main(["pick", *argv, "--json"])
        return rc, json.loads(out.getvalue())

    def test_support_csm_picks_neon_then_sonnet_then_exits_3_never_grok(self):
        rc, res = self._run_pick(["--role", "support-csm"])
        self.assertEqual(rc, 0)
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"]),
                         ("antigravity", "gemini-4-neon-high"))
        self.assertNotIn("grok", [c["provider"] for c in res["candidates"]])

        rc_fb, res_fb = self._run_pick(["--role", "support-csm"], blocked=("antigravity",))
        self.assertEqual(rc_fb, 0)
        self.assertEqual((res_fb["selected"]["provider"], res_fb["selected"]["model"], res_fb["selected"].get("effort")),
                         ("claude", "sonnet", "medium"))
        self.assertNotIn("grok", [c["provider"] for c in res_fb["candidates"]])

        rc_q, res_q = self._run_pick(["--role", "support-csm"], blocked=("antigravity", "claude"))
        self.assertEqual((rc_q, res_q["queue"], res_q["selected"]), (3, True, None))
        self.assertNotIn("grok", [c["provider"] for c in res_q["candidates"]])

    def test_support_csm_promotes_stale_helium_project_preset_to_neon(self):
        stale = os.path.join(self.tmp, "stale-presets.json")
        with open(stale, "w") as handle:
            json.dump({"roles": {"support-csm": {"tier": "workhorse", "chain": [
                {"provider": "antigravity", "model": "gemini-helium-high"},
                {"provider": "claude", "model": "sonnet", "effort": "medium"},
            ]}}}, handle)
        rc, res = self._run_pick(["--role", "support-csm"], presets=stale)
        self.assertEqual(rc, 0)
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"]),
                         ("antigravity", "gemini-4-neon-high"))

    def test_helium_workhorse_and_light_roles_stay_on_helium(self):
        for role in ("release-manager", "fullstack-dev", "fullstack-dev-small"):
            with self.subTest(role=role):
                rc, res = self._run_pick(["--role", role])
                self.assertEqual(rc, 0)
                self.assertEqual((res["selected"]["provider"], res["selected"]["model"]),
                                 ("antigravity", "gemini-helium-high"))
