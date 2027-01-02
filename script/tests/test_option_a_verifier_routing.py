"""Unit tests for Option A risk-aware verifier routing and quality monitoring canary (#3671)."""
import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

TESTS_DIR = Path(__file__).resolve().parent
SCRIPT_DIR = TESTS_DIR.parent
ROOT_DIR = SCRIPT_DIR.parent

sys.path.insert(0, str(TESTS_DIR))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs


def _load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ug = _load_module("ug_option_a", SCRIPT_DIR / "usage-gate.py")
fw = _load_module("fw_option_a", SCRIPT_DIR / "fleet-watch.py")

HEAD = "a" * 40


def _iso(epoch_ts):
    return datetime.fromtimestamp(epoch_ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _write_json(path, payload):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload), encoding="utf-8")


def _agy_doc(ts, reset_iso, claude_wk=80, gemini_wk=80):
    return {
        "schema": 1,
        "generated_at": _iso(ts),
        "generated_at_epoch": int(ts),
        "agy": {
            "signed_in": True,
            "pools": {
                "claude": {"weekly_remaining_pct": claude_wk, "weekly_resets_at": reset_iso},
                "gemini-pro": {"weekly_remaining_pct": gemini_wk, "weekly_resets_at": reset_iso},
            },
        },
    }


def _claude_limit_doc(ts, reset_ts, pct):
    return {"_written_at": int(ts), "seven_day": {"used_percentage": pct, "resets_at": reset_ts}}


class UsageGateOptionATest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ug-option-a-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "usage-gate"
        self.state.mkdir(parents=True)
        self.local_tele = self.tmp / "host-telemetry.json"
        self.banner = self.tmp / "antigravity-banner.json"
        self.fleet_pull = self.tmp / "fleet-pull.json"
        _write_json(self.fleet_pull, {"grok_hosts": []})
        raw_cfg = json.loads((SCRIPT_DIR / "usage-gate.config.json").read_text(encoding="utf-8"))
        raw_cfg.pop("pauses", None)
        self.cfg = self.tmp / "usage-gate.config.json"
        _write_json(self.cfg, raw_cfg)
        self.presets = ROOT_DIR / ".orca" / "presets.json"
        self.now = time.time()
        self.fut_ts = self.now + 3 * 86400
        self.fut_iso = _iso(self.fut_ts)

        self._orig = (ug.STATE, ug.CONFIG, ug.HOST_TELEMETRY_FILE, ug.BANNER_FILE, ug.SSH)
        ug.STATE = str(self.state)
        ug.CONFIG = str(self.cfg)
        ug.HOST_TELEMETRY_FILE = str(self.local_tele)
        ug.BANNER_FILE = str(self.banner)
        ug.SSH = ""
        self.addCleanup(self._restore)

    def _restore(self):
        ug.STATE, ug.CONFIG, ug.HOST_TELEMETRY_FILE, ug.BANNER_FILE, ug.SSH = self._orig

    def _set_quota(self, claude_used=20.0, agy_claude_rem=80, agy_gemini_rem=80):
        _write_json(self.state / "claude-rate-limits.json", _claude_limit_doc(self.now, self.fut_ts, claude_used))
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=agy_claude_rem, gemini_wk=agy_gemini_rem))

    def _cli(self, argv):
        env = {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.banner),
            "USAGE_GATE_PRESETS": str(self.presets),
            "USAGE_GATE_PROJECT_PRESETS": "",
            "USAGE_GATE_SSH": "",
            "FLEET_PULL_CONFIG": str(self.fleet_pull),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.tmp / "no-runtime-pauses.json"),
            "USAGE_GATE_FLEET_PAUSES": str(self.tmp / "no-fleet-pauses.json"),
            "CLAUDE_CONFIG_DIR": "",
        }
        stdout, stderr = io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "ORCA", "false"), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=None), \
                mock.patch.object(ug, "claude_switch", return_value=None), \
                mock.patch.object(ug, "claude_combined", return_value=None), \
                mock.patch.object(ug, "claude_refresh", return_value=None), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                mock.patch.object(ug, "antigravity_fetch", return_value=None), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stdout(stdout), \
                contextlib.redirect_stderr(stderr):
            rc = ug.main(argv)
        raw = stdout.getvalue().strip()
        return rc, (json.loads(raw) if raw.startswith("{") else raw), stderr.getvalue()

    def test_low_risk_gemini_pr_selects_claude_sonnet_for_review_and_other_gemini_for_qa(self):
        self._set_quota(claude_used=20.0, agy_claude_rem=80, agy_gemini_rem=80)
        for review_role in ("reviewer", "reviewer_light"):
            with self.subTest(review_role=review_role):
                rc, res, err = self._cli([
                    "pick", "--role", review_role, "--risk", "low",
                    "--avoid-family", "gemini", "--avoid-model", "gemini-helium-high", "--json",
                ])
                self.assertEqual(rc, 0, (res, err))
                self.assertEqual((res["selected"]["provider"], res["selected"]["model"]), ("claude", "sonnet"))
                self.assertEqual(res["verifier_mode"], "cross-family")
                self.assertFalse(res["selected"].get("same_family_fallback"))

        for builder_model, expected_verifier in (
            ("gemini-4-neon-high", "gemini-helium-high"),
            ("gemini-helium-high", "gemini-4-neon-high"),
        ):
            with self.subTest(builder_model=builder_model):
                rc, res, err = self._cli([
                    "pick", "--role", "qa-sdet", "--risk", "low",
                    "--avoid-family", "gemini", "--avoid-model", builder_model, "--json",
                ])
                self.assertEqual(rc, 0, (res, err))
                sel = res["selected"]
                self.assertEqual((sel["provider"], sel["model"]), ("antigravity", expected_verifier))
                self.assertTrue(sel.get("same_family_fallback"))
                self.assertTrue(sel.get("option_a_same_family"))
                self.assertEqual(sel.get("tag"), "same-family-different-model")
                self.assertEqual(res["verifier_mode"], "same-family")
                self.assertIn("same-family-different-model", err)

    def test_high_risk_refuses_same_family_and_keeps_cross_family_claude_opus_fable(self):
        self._set_quota(claude_used=20.0, agy_claude_rem=80, agy_gemini_rem=80)
        rc, res, _err = self._cli([
            "pick", "--role", "qa-sdet", "--risk", "high",
            "--avoid-family", "gemini", "--avoid-model", "gemini-4-neon-high", "--json",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"]), ("claude", "opus"))
        self.assertEqual(res["verifier_mode"], "cross-family")
        self.assertFalse(res["selected"].get("option_a_same_family"))

        # Contradictory --risk low --sensitive fails closed to high-risk Fable ahead of Opus.
        rc_s, res_s, _err_s = self._cli([
            "pick", "--role", "qa-sdet", "--risk", "low", "--sensitive",
            "--avoid-family", "gemini", "--avoid-model", "gemini-4-neon-high", "--json",
        ])
        self.assertEqual(rc_s, 0)
        self.assertEqual(res_s["risk"], "high")
        self.assertEqual((res_s["selected"]["provider"], res_s["selected"]["model"]), ("claude", "fable"))
        self.assertEqual(res_s["verifier_mode"], "cross-family")

        # Negative path: when Claude is blocked, high-risk qa-sdet refuses same-family Gemini and queues (exit 3).
        self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80)
        rc_q, res_q, err_q = self._cli([
            "pick", "--role", "qa-sdet", "--risk", "high",
            "--avoid-family", "gemini", "--avoid-model", "gemini-4-neon-high", "--json",
        ])
        self.assertEqual(rc_q, 3, (res_q, err_q))
        self.assertIsNone(res_q["selected"])
        self.assertTrue(res_q["queue"])
        self.assertNotIn("same-family-different-model", err_q)

    def test_same_model_rejected_fail_closed_in_pick_and_validate_verifier(self):
        # 1. With the only other Gemini model failed and Claude blocked, pick refuses the builder's own model.
        self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80)
        rc, res, _err = self._cli([
            "pick", "--role", "qa-sdet", "--risk", "low",
            "--avoid-family", "gemini", "--avoid-model", "gemini-4-neon-high",
            "--failed", "antigravity:gemini-helium-high", "--json",
        ])
        self.assertEqual(rc, 3, res)
        self.assertIsNone(res["selected"])

        # 2. Without --avoid-model, --risk low never blindly selects a same-family Gemini model.
        self._set_quota(claude_used=20.0, agy_claude_rem=80, agy_gemini_rem=80)
        rc_no_am, res_no_am, _ = self._cli([
            "pick", "--role", "qa-sdet", "--risk", "low", "--avoid-family", "gemini", "--json",
        ])
        self.assertEqual(rc_no_am, 0)
        self.assertEqual(res_no_am["selected"]["provider"], "claude")
        self.assertFalse(res_no_am["selected"].get("option_a_same_family"))

        # 3. validate-verifier rejects exact and normalized same-model pairs even when tagged.
        for v_model in ("gemini-4-neon-high", "gemini-4-neon-low"):
            rc_v, res_v, _ = self._cli([
                "validate-verifier",
                "--builder-agent", "antigravity", "--builder-model", "gemini-4-neon-high",
                "--verifier-agent", "antigravity", "--verifier-model", v_model,
                "--tag", "same-family-different-model", "--json",
            ])
            self.assertEqual(rc_v, 1, res_v)
            self.assertFalse(res_v["ok"])
            self.assertEqual(res_v["reason"], "same_agent_model")

        # 4. validate-verifier accepts genuinely different Gemini model when tagged.
        rc_ok, res_ok, _ = self._cli([
            "validate-verifier",
            "--builder-agent", "antigravity", "--builder-model", "gemini-4-neon-high",
            "--verifier-agent", "antigravity", "--verifier-model", "gemini-helium-high",
            "--tag", "same-family-different-model", "--json",
        ])
        self.assertEqual(rc_ok, 0, res_ok)
        self.assertTrue(res_ok["ok"])
        self.assertEqual(res_ok["verifier_mode"], "same-family")

    def test_classify_verifier_risk_high_risk_triggers_and_safe_ui_paths(self):
        # Non-sensitive size:S and size:M UI/app PRs -> low risk.
        for size in ("S", "M"):
            risk, reasons = ug.classify_verifier_risk(
                labels=["P2", f"size:{size}"],
                issue_bodies=["Secops: exempt"],
                paths=["web/src/components/BookingCard.tsx", "web/src/lib/formatDate.ts"],
                size=size,
            )
            self.assertEqual((risk, reasons), ("low", []))

        # High-risk labels, Secops: required, size:L, and high-risk paths all fail closed to high.
        high_cases = [
            ("P0 label", {"labels": ["P0", "size:S"], "paths": ["web/src/components/Card.tsx"], "size": "S"}),
            ("bug label", {"labels": ["bug", "size:M"], "paths": ["web/src/components/Card.tsx"], "size": "M"}),
            ("size:L", {"labels": ["size:L"], "paths": ["web/src/components/Card.tsx"], "size": "L"}),
            ("Secops: required", {"labels": ["size:S"], "issue_bodies": ["Secops: required\n"], "paths": ["web/src/components/Card.tsx"], "size": "S"}),
            ("missing paths", {"labels": ["size:S"], "paths": None, "size": "S"}),
            ("auth path", {"labels": ["size:S"], "paths": ["src/auth/login.ts"], "size": "S"}),
            ("payment path", {"labels": ["size:S"], "paths": ["src/payments/charge.ts"], "size": "S"}),
            ("billing path", {"labels": ["size:M"], "paths": ["src/billing/plan.ts"], "size": "M"}),
            ("schema path", {"labels": ["size:S"], "paths": ["prisma/schema.prisma"], "size": "S"}),
            ("hooks path", {"labels": ["size:S"], "paths": [".claude/hooks/guard.sh"], "size": "S"}),
            ("protected ship.sh", {"labels": ["size:M"], "paths": ["script/ship.sh"], "size": "M"}),
            ("protected fleet-watch.py", {"labels": ["size:M"], "paths": ["script/fleet-watch.py"], "size": "M"}),
        ]
        for label, kwargs in high_cases:
            with self.subTest(case=label):
                risk, reasons = ug.classify_verifier_risk(**kwargs)
                self.assertEqual(risk, "high", (label, reasons))
                self.assertTrue(reasons)
        self.assertTrue(ug.is_high_risk_review_path("script/fleet-watch.py"))


class FleetWatchOptionARoutingTest(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        self.tmp = Path(tempfile.mkdtemp(prefix="fw-option-a-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        fw.USAGE_GATE_REFUSALS.clear()
        fw.USAGE_GATE_CALLS[0] = 0
        fw.begin_pass_counts()
        self.addCleanup(self._cleanup_pass)

    def _cleanup_pass(self):
        fw._PASS = None
        fw.end_pass_clock()

    def _cfg(self):
        root = self.tmp / "repo"
        root.mkdir(exist_ok=True)
        return {
            "local_host": "coord",
            "host_caps": {"coord": 4, "remote1": 4},
            "worker_placement": {"order": ["coord", "remote1"]},
            "babysit": {
                "enabled": True,
                "repos": ["o/r"],
                "startup": str(self.tmp / "worker-startup.sh"),
                "run": "run_opt_a",
                "from_terminal": "term_1",
                "repo_roots": {"o/r": str(root)},
            },
        }

    def _pr(self, number, model, labels, files, body_extra=""):
        return {
            "number": number,
            "state": "OPEN",
            "isDraft": False,
            "headRefOid": HEAD,
            "headRefName": f"feat-{number}",
            "title": f"feat {number}",
            "body": f"Builder: agent=antigravity model={model}\n{body_extra}",
            "labels": [{"name": lbl} for lbl in labels],
            "files": [{"path": p} for p in files],
            "comments": [{"body": f"Review: PASS head={HEAD} model=sonnet"}],
            "statusCheckRollup": [{"name": "head-checks", "status": "COMPLETED", "conclusion": "SUCCESS"}],
        }

    def test_pr_verifier_risk_and_babysit_option_a_dispatch(self):
        safe_pr = self._pr(50, "gemini-helium-high", ["P2", "size:M"], ["web/src/components/Card.tsx"])
        risk_safe, _ = fw.pr_verifier_risk("o/r", safe_pr)
        self.assertEqual(risk_safe, "low")

        for name, pr_row in (
            ("P0", self._pr(51, "gemini-helium-high", ["P0", "size:S"], ["web/src/components/Card.tsx"])),
            ("size:L", self._pr(52, "gemini-helium-high", ["size:L"], ["web/src/components/Card.tsx"])),
            ("Secops: required", self._pr(53, "gemini-helium-high", ["size:S"], ["web/src/components/Card.tsx"], "Secops: required\n")),
            ("billing", self._pr(54, "gemini-helium-high", ["size:M"], ["web/src/billing/checkout.ts"])),
            ("hooks", self._pr(55, "gemini-helium-high", ["size:S"], [".claude/hooks/guard.sh"])),
        ):
            with self.subTest(case=name):
                r, _ = fw.pr_verifier_risk("o/r", pr_row)
                self.assertEqual(r, "high")

        # Non-sensitive PR routes to same-family-different-model Gemini and stamps Tag: same-family-different-model.
        seen_calls, started, briefs = [], [], []

        def fake_pick(role, **kw):
            seen_calls.append((role, dict(kw)))
            if kw.get("risk") == "low":
                return {
                    "role": role,
                    "selected": {
                        "provider": "antigravity",
                        "model": "gemini-4-neon-high",
                        "verdict": "allowed",
                        "headroom": 80.0,
                        "eligible": True,
                        "same_family_fallback": True,
                        "option_a_same_family": True,
                        "tag": "same-family-different-model",
                    },
                    "candidates": [
                        {"provider": "claude", "model": "opus", "verdict": "allowed", "headroom": 50.0, "eligible": True},
                        {
                            "provider": "antigravity", "model": "gemini-4-neon-high", "verdict": "allowed",
                            "headroom": 80.0, "eligible": True, "same_family_fallback": True, "option_a_same_family": True,
                        },
                    ],
                }
            return {
                "role": role,
                "selected": {"provider": "claude", "model": "opus", "verdict": "allowed", "headroom": 50.0, "eligible": True},
                "candidates": [{"provider": "claude", "model": "opus", "verdict": "allowed", "headroom": 50.0, "eligible": True}],
            }

        def fake_start(cmd):
            started.append(cmd)
            briefs.append(Path(cmd[cmd.index("--spec") + 1]).read_text(encoding="utf-8"))
            return fw.BabysitStartResult(0, "", f"dsp_{len(started)}")

        high_pr = self._pr(56, "gemini-helium-high", ["P0", "size:M"], ["web/src/components/Card.tsx"])
        with mock.patch.object(fw, "head_checks_status", return_value="SUCCESS"), \
                mock.patch.object(fw, "rework_needed_at_head", return_value=False), \
                mock.patch.object(fw, "review_passed_at_head", return_value=True), \
                mock.patch.object(fw, "pr_open_now", return_value="OPEN"), \
                mock.patch.object(fw, "pr_needs_browser", return_value=False), \
                mock.patch.object(fw, "body_gate_blocks_verifier", return_value=False), \
                mock.patch.object(fw, "live_verifier_for_pr", return_value=False), \
                mock.patch.object(fw, "_agy_signin", return_value=mock.Mock(usable=lambda *_a, **_k: True)):
            fw.babysit_pass(
                self._cfg(), {}, [], dry_run=False, now=time.time(),
                pr_fetch=lambda _repo: [safe_pr, high_pr],
                pick=fake_pick,
                start_worker=fake_start,
                owner_check=lambda *_a, **_kw: "",
                sibling_fetch=lambda _cfg: [],
            )

        self.assertEqual(len(started), 2)
        by_name = {cmd[cmd.index("--name") + 1]: (cmd[cmd.index("--agent") + 1], cmd[cmd.index("--model") + 1]) for cmd in started}
        self.assertEqual(by_name["verify-50"], ("antigravity", "gemini-4-neon-high"))
        self.assertEqual(by_name["verify-56"], ("claude", "opus"))
        self.assertIn("Tag: same-family-different-model", briefs[0])
        self.assertNotIn("same-family-different-model", briefs[1])
        risks_passed = [kw.get("risk") for _role, kw in seen_calls]
        self.assertEqual(risks_passed, ["low", "high"])


class ShipAndReviewOptionAIntegrationTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="opt-a-ship-review-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))

    def test_pr_review_routes_non_sensitive_to_sonnet_and_high_risk_to_reviewer_strong(self):
        fake_bin = self.tmp / "bin"
        fake_bin.mkdir()
        gate_log = self.tmp / "gate-log"
        posted = self.tmp / "posted"
        pr_body_file = self.tmp / "pr-body"
        files_json = self.tmp / "files-json"
        diff_file = self.tmp / "diff-patch"
        issue_json = self.tmp / "issue-json"
        real_state = self.tmp / "ug-state"
        real_state.mkdir()
        now = int(time.time())
        _write_json(real_state / "claude-rate-limits.json", _claude_limit_doc(now, now + 86400, 15.0))
        cfg_open = self.tmp / "ug-cfg.json"
        raw_cfg = json.loads((SCRIPT_DIR / "usage-gate.config.json").read_text(encoding="utf-8"))
        raw_cfg.pop("pauses", None)
        _write_json(cfg_open, raw_cfg)

        (fake_bin / "ps").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
        (fake_bin / "ps").chmod(0o755)
        (fake_bin / "claude").write_text("#!/usr/bin/env bash\nprintf 'Review: PASS\\nok\\n'\n", encoding="utf-8")
        (fake_bin / "claude").chmod(0o755)
        (fake_bin / "gh").write_text(f"""#!/usr/bin/env bash
case "$1" in
  repo) echo "fake/o" ;;
  pr)
    case "$2" in
      view)
        jq -nc --arg oid "{HEAD}" --arg body "$(cat "{pr_body_file}")" --argjson labels "${{FAKE_LABELS_JSON:-[]}}" \\
          '{{headRefOid:$oid,headRefName:"feat-x",state:"OPEN",title:"feat: ui",body:$body,labels:$labels,closingIssuesReferences:[{{number:41}}],commits:[]}}'
        ;;
      diff) cat "{diff_file}" ;;
      comment) cp "${{@: -1}}" "{posted}" ;;
      edit) ;;
    esac ;;
  issue)
    case "$*" in
      *--jq*labels*|*labels*--jq*) echo "${{FAKE_ISSUE_LABEL:-P2}}" ;;
      *) cat "{issue_json}" ;;
    esac ;;
  api)
    if [[ "$2" == "user" ]]; then echo "reviewer"
    elif [[ "$*" == *"/issues/"*"/comments"* ]]; then echo "[]"
    elif [[ "$*" == *"/pulls/"*"/files"* ]]; then cat "{files_json}"
    elif [[ "$*" == *"/contents/.agents/head-checks.conf"* ]]; then echo "HTTP 404" >&2; exit 1
    elif [[ "$*" == *"/contents/"* ]]; then printf 'export const x = 1;\\n'
    elif [[ "$*" == *"/tarball/"* ]]; then
      mkdir -p "{self.tmp}/tar/r"; touch "{self.tmp}/tar/r/a.ts"; tar -czf - -C "{self.tmp}/tar" r; rm -rf "{self.tmp}/tar"
    fi ;;
esac
""", encoding="utf-8")
        (fake_bin / "gh").chmod(0o755)

        gate_wrapper = fake_bin / "gate-wrap"
        gate_wrapper.write_text(f"""#!/usr/bin/env bash
echo "$*" >> "{gate_log}"
exec python3 "{SCRIPT_DIR / 'usage-gate.py'}" "$@"
""", encoding="utf-8")
        gate_wrapper.chmod(0o755)

        def run_review(labels_json, issue_label, issue_body, path_name):
            gate_log.unlink(missing_ok=True)
            posted.unlink(missing_ok=True)
            pr_body_file.write_text(
                "## Self-check\n```\nnpx playwright test button.spec.ts\n```\n1 passed (390x844)\n\nCloses #41\nMobile parity: web-only (unit fixture)\nBuilder: agent=antigravity model=gemini-helium-high\n",
                encoding="utf-8",
            )
            files_json.write_text(json.dumps([{"filename": path_name, "additions": 10, "deletions": 2}]), encoding="utf-8")
            diff_file.write_text(
                f"diff --git a/{path_name} b/{path_name}\n--- a/{path_name}\n+++ b/{path_name}\n@@ -1 +1,2 @@\n+export const y = 1;\n",
                encoding="utf-8",
            )
            issue_json.write_text(
                json.dumps({"number": 41, "title": "t", "labels": [{"name": issue_label}], "body": issue_body}),
                encoding="utf-8",
            )
            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                "GITHUB_REPOSITORY": "fake/o",
                "REVIEW_USAGE_GATE": str(gate_wrapper),
                "FAKE_LABELS_JSON": labels_json,
                "FAKE_ISSUE_LABEL": issue_label,
                "USAGE_GATE_PRESETS": str(ROOT_DIR / ".orca" / "presets.json"),
                "USAGE_GATE_PROJECT_PRESETS": "",
                "USAGE_GATE_ORCA": "false",
                "USAGE_GATE_STATE": str(real_state),
                "USAGE_GATE_CONFIG": str(cfg_open),
                "USAGE_GATE_BANNER_FILE": str(self.tmp / "no-banner.json"),
                "USAGE_GATE_GROK_FILE": str(self.tmp / "no-grok.json"),
                "USAGE_GATE_FLEET_PAUSES": "/nonexistent",
                "USAGE_GATE_RUNTIME_PAUSES": "/nonexistent",
                "HOST_TELEMETRY_FILE": "/nonexistent",
                "FLEET_PULL_CONFIG": "/nonexistent",
                "CLAUDE_CONFIG_DIR": "",
                "CLAUDE_CODE_OAUTH_TOKEN": "tok-test",
            }
            env.pop("AUTHOR_FAMILY", None)
            return subprocess.run(
                ["bash", str(SCRIPT_DIR / "pr-review.sh"), "7", HEAD],
                capture_output=True, text=True, env=env, timeout=60,
            )

        # 1. Non-sensitive size:S UI PR built by Gemini -> cross-family Claude Sonnet (--risk low).
        r_low = run_review('[{"name":"size:S"}]', "P2", "UI tweak", "web/src/components/Button.tsx")
        self.assertEqual(r_low.returncode, 0, r_low.stderr)
        self.assertIn("--risk low", gate_log.read_text(encoding="utf-8"))
        self.assertRegex(posted.read_text(encoding="utf-8"), rf"^Review: PASS head={HEAD} model=sonnet\b")

        # 2. P0 PR built by Gemini -> reviewer_strong + --risk high -> Claude Opus.
        r_p0 = run_review('[{"name":"P0"},{"name":"size:S"}]', "P0", "Urgent fix", "web/src/components/Button.tsx")
        self.assertEqual(r_p0.returncode, 0, r_p0.stderr)
        gl = gate_log.read_text(encoding="utf-8")
        self.assertIn("--role reviewer_strong", gl)
        self.assertIn("--risk high", gl)
        self.assertRegex(posted.read_text(encoding="utf-8"), rf"^Review: PASS head={HEAD} model=opus\b")

        # 3. Secops: required PR -> reviewer_strong + --risk high -> Claude Opus.
        r_sec = run_review('[{"name":"size:M"}]', "P2", "Secops: required\n", "web/src/components/Button.tsx")
        self.assertEqual(r_sec.returncode, 0, r_sec.stderr)
        gl_sec = gate_log.read_text(encoding="utf-8")
        self.assertIn("--role reviewer_strong", gl_sec)
        self.assertIn("--risk high", gl_sec)
        self.assertRegex(posted.read_text(encoding="utf-8"), rf"^Review: PASS head={HEAD} model=opus\b")

    def test_ship_sh_accepts_tagged_different_gemini_rejects_same_model_and_logs_audit(self):
        audit_log = self.tmp / "ship-audit.log"
        # Reuse the repo's real ship fixture harness in a bash subshell so ship.sh runs end-to-end.
        script = f"""
set -uo pipefail
here="{SCRIPT_DIR}"
source "{TESTS_DIR / 'lib' / 'ship-fixture.sh'}"
export SHIP_AUDIT_LOG="{audit_log}"

# 1. Option A tagged same-family-different-model Gemini Verdict ships cleanly and logs verifier_mode=same-family.
mf_pr_add 401 feat-opt-a-ok $'## Self-check\\n```\\nnpx playwright test card.spec.ts\\n```\\n1 passed (390x844)\\nMobile parity: web-only (unit fixture)\\nBuilder: agent=antigravity model=gemini-helium-high\\n' web/src/components/Card401.tsx
h401=$(jq -r .headRefOid "$MF_GH_DIR/pr-401.json")
set_checks 401 "$green_checks"
gh pr comment 401 --repo example/repo --body "$(printf 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a agent=antigravity model=gemini-4-neon-high\\nTag: same-family-different-model\\n' "$h401")" >/dev/null
run_ship --repo example/repo --pr 401
[ "$SHIP_RC" -eq 0 ] || {{ echo "401 failed: $SHIP_OUT" >&2; exit 1; }}

# 2. Cross-family Claude Opus Verdict ships cleanly and logs verifier_mode=cross-family.
mf_pr_add 402 feat-opt-a-cf $'## Self-check\\n```\\nnpx playwright test card.spec.ts\\n```\\n1 passed (390x844)\\nMobile parity: web-only (unit fixture)\\nBuilder: agent=antigravity model=gemini-helium-high\\n' web/src/components/Card402.tsx
h402=$(jq -r .headRefOid "$MF_GH_DIR/pr-402.json")
set_checks 402 "$green_checks"
gh pr comment 402 --repo example/repo --body "Verdict: PASS head=$h402 verifier=ctx_v author=ctx_a agent=claude model=opus" >/dev/null
run_ship --repo example/repo --pr 402
[ "$SHIP_RC" -eq 0 ] || {{ echo "402 failed: $SHIP_OUT" >&2; exit 1; }}

# 3. Negative path: exact same Gemini agent+model is rejected fail-closed even with Tag: same-family-different-model.
mf_pr_add 403 feat-opt-a-same $'## Self-check\\n```\\nnpx playwright test card.spec.ts\\n```\\n1 passed (390x844)\\nMobile parity: web-only (unit fixture)\\nBuilder: agent=antigravity model=gemini-4-neon-high\\n' web/src/components/Card403.tsx
h403=$(jq -r .headRefOid "$MF_GH_DIR/pr-403.json")
set_checks 403 "$green_checks"
gh pr comment 403 --repo example/repo --body "$(printf 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a agent=antigravity model=gemini-4-neon-high\\nTag: same-family-different-model\\n' "$h403")" >/dev/null
run_ship --repo example/repo --pr 403
[ "$SHIP_RC" -ne 0 ] || {{ echo "403 unexpectedly passed: $SHIP_OUT" >&2; exit 1; }}
grep -Fq "same agent and model" <<<"$SHIP_OUT" || {{ echo "403 wrong msg: $SHIP_OUT" >&2; exit 1; }}

# 4. Negative path: normalized same Gemini model (neon-low vs neon-high) is also rejected fail-closed.
mf_pr_add 404 feat-opt-a-norm $'## Self-check\\n```\\nnpx playwright test card.spec.ts\\n```\\n1 passed (390x844)\\nMobile parity: web-only (unit fixture)\\nBuilder: agent=antigravity model=gemini-4-neon-high\\n' web/src/components/Card404.tsx
h404=$(jq -r .headRefOid "$MF_GH_DIR/pr-404.json")
set_checks 404 "$green_checks"
gh pr comment 404 --repo example/repo --body "$(printf 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a agent=antigravity model=gemini-4-neon-low\\nTag: same-family-different-model\\n' "$h404")" >/dev/null
run_ship --repo example/repo --pr 404
[ "$SHIP_RC" -ne 0 ] || {{ echo "404 unexpectedly passed: $SHIP_OUT" >&2; exit 1; }}
grep -Fq "same agent and model" <<<"$SHIP_OUT" || {{ echo "404 wrong msg: $SHIP_OUT" >&2; exit 1; }}
"""
        proc = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=120)
        self.assertEqual(proc.returncode, 0, proc.stdout + "\n" + proc.stderr)
        log_text = audit_log.read_text(encoding="utf-8")
        self.assertRegex(log_text, r"pr=401 .*verifier_mode=same-family verifier_model=gemini-4-neon-high")
        self.assertRegex(log_text, r"pr=402 .*verifier_mode=cross-family verifier_model=opus")
        self.assertNotIn("pr=403 ", log_text)
        self.assertNotIn("pr=404 ", log_text)


class CanaryMetricsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="opt-a-canary-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.metrics_script = SCRIPT_DIR / "team-audit-metrics.ts"

    def _run_metrics(self, payload, ship_audit_lines=None):
        fx = self.tmp / "fixture.json"
        fx.write_text(json.dumps(payload), encoding="utf-8")
        cmd = ["bun", str(self.metrics_script), "--fixture", str(fx), "--json"]
        if ship_audit_lines is not None:
            log_path = self.tmp / "ship-audit.log"
            log_path.write_text("\n".join(ship_audit_lines) + "\n", encoding="utf-8")
            cmd += ["--ship-audit", str(log_path)]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout)

    def _make_pr(self, num, merged_at, *, mode=None, first_verdict="PASS", has_fail=None, title="feat: ui", labels=(), body="", followup=None):
        row = {
            "number": num,
            "title": title,
            "mergedAt": merged_at,
            "labels": list(labels),
            "firstChecksConclusion": "success",
            "closingIssue": None,
            "firstVerdict": first_verdict,
        }
        if mode is not None:
            row["verifierMode"] = mode
        if has_fail is not None:
            row["hasVerdictFail"] = has_fail
        if body:
            row["body"] = body
        if followup is not None:
            row["followupDefectWithin72h"] = followup
        return row

    def test_catch_rate_72h_followup_ship_audit_parse_and_shadow_sample(self):
        base = datetime(2027, 1, 2, 12, 0, 0, tzinfo=timezone.utc)
        iso = lambda dt: dt.strftime("%Y-%m-%dT%H:%M:%SZ")
        prs = [
            # 5 same-family PRs (classified via ship-audit.log); PR 101 caught a FAIL, PR 102 reverted within 24h, PR 103 fixed after 80h (>72h, not counted)
            self._make_pr(101, iso(base - timedelta(hours=100)), first_verdict="FAIL"),
            self._make_pr(102, iso(base - timedelta(hours=90)), first_verdict="PASS"),
            self._make_pr(103, iso(base - timedelta(hours=95)), first_verdict="PASS"),
            self._make_pr(104, iso(base - timedelta(hours=50)), first_verdict="PASS"),
            self._make_pr(105, iso(base - timedelta(hours=40)), first_verdict="PASS"),
            # Follow-up revert for PR 102 within 24h (cross-family)
            self._make_pr(201, iso(base - timedelta(hours=66)), title="revert: undo #102", labels=["bug"], first_verdict="PASS"),
            # Follow-up fix for PR 103 after 80h (>72h -> should NOT count against PR 103)
            self._make_pr(202, iso(base - timedelta(hours=15)), title="fix: follow-up for #103", labels=["bug"], first_verdict="FAIL"),
            # Another cross-family PR
            self._make_pr(203, iso(base - timedelta(hours=30)), first_verdict="PASS"),
        ]
        audit_lines = [
            f"ship {iso(base - timedelta(hours=100))} repo=mingster/dotfiles pr=101 head={HEAD} merge_sha={HEAD} lane=verdict verifier_mode=same-family verifier_model=gemini-4-neon-high",
            f"ship {iso(base - timedelta(hours=90))} repo=mingster/dotfiles pr=102 head={HEAD} merge_sha={HEAD} lane=verdict verifier_mode=same-family verifier_model=gemini-helium-high",
            f"ship {iso(base - timedelta(hours=95))} repo=mingster/dotfiles pr=103 head={HEAD} merge_sha={HEAD} lane=verdict verifier_mode=same-family verifier_model=gemini-4-neon-high",
            f"ship {iso(base - timedelta(hours=50))} repo=mingster/dotfiles pr=104 head={HEAD} merge_sha={HEAD} lane=verdict verifier_mode=same-family verifier_model=gemini-helium-high",
            f"ship {iso(base - timedelta(hours=40))} repo=mingster/dotfiles pr=105 head={HEAD} merge_sha={HEAD} lane=verdict verifier_mode=same-family verifier_model=gemini-4-neon-high",
            f"ship {iso(base - timedelta(hours=66))} repo=mingster/dotfiles pr=201 head={HEAD} merge_sha={HEAD} lane=verdict verifier_mode=cross-family verifier_model=opus",
            f"ship {iso(base - timedelta(hours=15))} repo=mingster/dotfiles pr=202 head={HEAD} merge_sha={HEAD} lane=verdict verifier_mode=cross-family verifier_model=opus",
            f"ship {iso(base - timedelta(hours=30))} repo=mingster/dotfiles pr=203 head={HEAD} merge_sha={HEAD} lane=verdict verifier_mode=cross-family verifier_model=sonnet",
        ]
        payload = {"now": iso(base), "repo": "mingster/dotfiles", "prs": prs, "issues": []}
        m1 = self._run_metrics(payload, audit_lines)
        m2 = self._run_metrics(payload, audit_lines)

        self.assertEqual(m1["same_family_verdict_fail_catch_rate"], "0.2")
        self.assertEqual(m1["same_family_verdict_fail_catch_rate_n"], "5")
        self.assertEqual(m1["same_family_rubber_stamp_rate"], "0.8")
        self.assertEqual(m1["cross_family_verdict_fail_catch_rate"], "0.33")
        self.assertEqual(m1["cross_family_verdict_fail_catch_rate_n"], "3")
        # 1/5 same-family PRs (PR 102) had a 72h follow-up defect; 0/3 cross-family PRs had one -> >2x baseline alert!
        self.assertEqual(m1["same_family_72h_followup_defect_rate"], "0.2")
        self.assertEqual(m1["cross_family_72h_followup_defect_rate"], "0")
        self.assertEqual(m1["verifier_canary_rollback_alert"], "true")
        self.assertEqual(m1["verifier_canary_alert_reasons"], "followup_defect_rate_exceeded")

        # Shadow-audit sample: deterministic 3 PRs chosen from the 5 same-family PRs.
        self.assertEqual(m1["verifier_shadow_audit_sample_n"], "3")
        self.assertEqual(m1["verifier_shadow_audit_sample"], m2["verifier_shadow_audit_sample"])
        sample_nums = {int(tok.lstrip("#")) for tok in m1["verifier_shadow_audit_sample"].split(",")}
        self.assertEqual(len(sample_nums), 3)
        self.assertTrue(sample_nums.issubset({101, 102, 103, 104, 105}))

    def test_canary_rollback_alert_threshold_boundaries(self):
        now_iso = "2027-01-02T12:00:00Z"
        merged_iso = "2027-01-01T12:00:00Z"

        # 1. 19 same-family PRs @ 100% rubber-stamp -> below >=20 PR minimum -> NO alert.
        prs_19 = [self._make_pr(i, merged_iso, mode="same-family", first_verdict="PASS", followup=False) for i in range(1, 20)]
        m_19 = self._run_metrics({"now": now_iso, "prs": prs_19, "issues": []})
        self.assertEqual(m_19["same_family_rubber_stamp_rate"], "1")
        self.assertEqual(m_19["verifier_canary_rollback_alert"], "false")

        # 2. 20 same-family PRs @ exact 95% rubber-stamp (19 PASS, 1 FAIL) -> does NOT exceed 95% -> NO alert.
        prs_95 = [
            self._make_pr(i, merged_iso, mode="same-family", first_verdict=("FAIL" if i == 1 else "PASS"), followup=False)
            for i in range(1, 21)
        ]
        m_95 = self._run_metrics({"now": now_iso, "prs": prs_95, "issues": []})
        self.assertEqual(m_95["same_family_rubber_stamp_rate"], "0.95")
        self.assertEqual(m_95["verifier_canary_rollback_alert"], "false")

        # 3. 20 same-family PRs @ 100% rubber-stamp -> exceeds 95% over >=20 PRs -> ALERT.
        prs_100 = [self._make_pr(i, merged_iso, mode="same-family", first_verdict="PASS", followup=False) for i in range(1, 21)]
        m_100 = self._run_metrics({"now": now_iso, "prs": prs_100, "issues": []})
        self.assertEqual(m_100["verifier_canary_rollback_alert"], "true")
        self.assertEqual(m_100["verifier_canary_alert_reasons"], "rubber_stamp_rate_exceeded")

        # 4. 72h defect rate exact 2.0x baseline (10% vs 5%) -> NO alert; 3.0x (15% vs 5%) -> ALERT.
        cross_20 = [self._make_pr(100 + i, merged_iso, mode="cross-family", first_verdict="FAIL", followup=(i == 1)) for i in range(1, 21)]
        same_2x = [self._make_pr(i, merged_iso, mode="same-family", first_verdict="FAIL", followup=(i <= 2)) for i in range(1, 21)]
        m_2x = self._run_metrics({"now": now_iso, "prs": same_2x + cross_20, "issues": []})
        self.assertEqual(m_2x["verifier_canary_rollback_alert"], "false")

        same_3x = [self._make_pr(i, merged_iso, mode="same-family", first_verdict="FAIL", followup=(i <= 3)) for i in range(1, 21)]
        m_3x = self._run_metrics({"now": now_iso, "prs": same_3x + cross_20, "issues": []})
        self.assertEqual(m_3x["verifier_canary_rollback_alert"], "true")
        self.assertEqual(m_3x["verifier_canary_alert_reasons"], "followup_defect_rate_exceeded")

    def test_topr_preserves_body_for_72h_followup_defect_detection(self):
        probe = (
            'import { computeMetrics, toPr } from "./script/team-audit-metrics.ts";\n'
            'const pr1 = toPr({\n'
            '  number: 501, title: "feat: card", mergedAt: "2027-01-01T10:00:00Z",\n'
            '  body: "Builder: agent=antigravity model=gemini-helium-high\\n",\n'
            '  labels: { nodes: [] }, commits: { nodes: [] }, closingIssuesReferences: { nodes: [] },\n'
            '  comments: { nodes: [{ createdAt: "2027-01-01T09:50:00Z",\n'
            '    body: "Verdict: PASS head=" + "a".repeat(40) + " verifier=v author=a agent=antigravity model=gemini-4-neon-high\\nTag: same-family-different-model" }] },\n'
            '});\n'
            'const pr2 = toPr({\n'
            '  number: 502, title: "fix: restore card layout", mergedAt: "2027-01-02T08:00:00Z",\n'
            '  body: "Reverts #501 after layout regression\\nBuilder: agent=antigravity model=gemini-helium-high\\n",\n'
            '  labels: { nodes: [{ name: "bug" }] }, commits: { nodes: [] }, closingIssuesReferences: { nodes: [] },\n'
            '  comments: { nodes: [{ createdAt: "2027-01-02T07:50:00Z",\n'
            '    body: "Verdict: PASS head=" + "b".repeat(40) + " verifier=v author=a agent=claude model=opus" }] },\n'
            '});\n'
            'const m = computeMetrics({ now: "2027-01-02T12:00:00Z", prs: [pr1, pr2], issues: [] }, 7);\n'
            'console.log(JSON.stringify({ body: pr2.body, rate: m.same_family_72h_followup_defect_rate, alert: m.verifier_canary_rollback_alert }));\n'
        )
        proc = subprocess.run(["bun", "-e", probe], cwd=str(ROOT_DIR), capture_output=True, text=True, timeout=30)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = json.loads(proc.stdout.strip())
        self.assertIn("Reverts #501", out["body"])
        self.assertEqual(out["rate"], "1")
        self.assertEqual(out["alert"], "true")


if __name__ == "__main__":
    unittest.main()
