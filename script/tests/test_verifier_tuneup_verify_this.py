"""Unit tests for verifier tune-up and verify-this structured proof (#3672)."""
import importlib.util
import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
QA_ROLE = ROOT / "templates" / "agent-team" / ".claude" / "agents" / "qa-sdet.md"
QA_EXEC = ROOT / "templates" / "agent-team" / "docs" / "agents" / "qa-sdet-execution.md"
MODEL_ROUTING = ROOT / "templates" / "agent-team" / ".claude" / "model-routing.md"
PREAMBLE_PATH = ROOT / "script" / "worker-preamble.py"
POST_VERDICT = ROOT / "script" / "post-verdict.sh"
HEAD_SHA = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"


def _load_preamble():
    spec = importlib.util.spec_from_file_location("worker_preamble_3672", PREAMBLE_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _frontmatter(path: Path) -> dict[str, str]:
    text = path.read_text(encoding="utf-8")
    m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    assert m, f"missing YAML frontmatter in {path}"
    data: dict[str, str] = {}
    for line in m.group(1).splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            data[k.strip()] = v.strip()
    return data


def _seed_pstack(home: Path) -> None:
    for rel in (
        ".agents/skills/poteto-mode/worker.md",
        ".agents/skills/poteto-mode/SKILL.md",
        ".agents/skills/orca-adapter/ORCA-ADAPTER.md",
        ".claude/agents/qa-sdet.md",
        ".claude/agents/fullstack-dev.md",
        ".claude/agents/ux-uat.md",
        ".claude/agents/release-manager.md",
        ".claude/agents/muggle.md",
    ):
        f = home / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(f"fixture {rel}\n", encoding="utf-8")


class TestQaSdetRoleAndDocs(unittest.TestCase):
    def test_qa_sdet_frontmatter_aligns_with_model_routing(self):
        fm = _frontmatter(QA_ROLE)
        self.assertNotEqual(fm.get("model"), "fable", "qa-sdet.md must not hardcode stale model: fable")
        self.assertEqual(fm.get("model"), "opus")
        self.assertEqual(fm.get("effort"), "high")
        routing = MODEL_ROUTING.read_text(encoding="utf-8")
        self.assertIn("`qa-sdet` and `reviewer_strong` default to Claude `opus` high ahead of `fable` high", routing)

    def test_qa_sdet_docs_state_no_rerun_and_verify_this_rules(self):
        role_text = QA_ROLE.read_text(encoding="utf-8")
        exec_text = QA_EXEC.read_text(encoding="utf-8")
        for text in (role_text, exec_text):
            self.assertIn("Checks: PASS", text)
            self.assertIn("NEVER rerun `checks-local.sh`", text)
            self.assertIn("full lint", text)
            self.assertIn("full `tsc`", text)
            self.assertIn("verify-this", text)
            self.assertIn("Baseline vs Treatment:", text)
            self.assertIn("VERIFIED", text)
        self.assertIn("--claim", exec_text)
        self.assertIn("--baseline", exec_text)
        self.assertIn("--treatment", exec_text)
        self.assertIn("fails closed", exec_text)


class TestWorkerPreambleQaGuardrail(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name) / "home"
        self.dotfiles = Path(self.tmp.name) / "dotfiles"
        self.dotfiles.mkdir()
        _seed_pstack(self.home)
        self.mod = _load_preamble()

    def test_qa_sdet_block_and_cli_emit_no_rerun_guardrail(self):
        for role in ("qa-sdet", " QA-SDET "):
            out = self.mod.block(role, home=str(self.home), dotfiles=str(self.dotfiles))
            self.assertIn("Checks: PASS", out)
            self.assertIn("NEVER rerun `checks-local.sh`", out)
            self.assertIn("full lint", out)
            self.assertIn("full `tsc`", out)
            self.assertIn("targeted tests", out)
            self.assertNotIn("check-pr-body.sh", out)

        proc = subprocess.run(
            ["python3", str(PREAMBLE_PATH), "--role", "qa-sdet", "--home", str(self.home), "--dotfiles", str(self.dotfiles)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("NEVER rerun `checks-local.sh`", proc.stdout)
        self.assertIn("full `tsc`", proc.stdout)
        self.assertIn("full lint", proc.stdout)

    def test_qa_sdet_prepend_is_idempotent_across_input_forms(self):
        samples = (
            "Refs owner/repo#1\n",
            "Read:\n- /x/poteto-mode/SKILL.md\n- /x/ORCA-ADAPTER.md\n\nRefs owner/repo#1\n",
            f"Read {self.home}/.agents/skills/poteto-mode/worker.md before anything else.\n\nRefs owner/repo#1\n",
        )
        for sample in samples:
            once = self.mod.prepend(sample, "qa-sdet", home=str(self.home), dotfiles=str(self.dotfiles))
            self.assertEqual(once.count("NEVER rerun `checks-local.sh`"), 1, once)
            self.assertNotIn("check-pr-body.sh", once)
            twice = self.mod.prepend(once, "qa-sdet", home=str(self.home), dotfiles=str(self.dotfiles))
            self.assertEqual(twice, once)

    def test_non_qa_roles_do_not_receive_qa_guardrail(self):
        for role in ("fullstack-dev", "ux-uat", "release-manager", "muggle", "unknown-role", ""):
            out = self.mod.block(role, home=str(self.home), dotfiles=str(self.dotfiles))
            self.assertNotIn("NEVER rerun `checks-local.sh`", out, role)


class TestPostVerdictVerifyThis(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin_dir = self.root / "bin"
        self.gh_dir = self.root / "gh"
        self.bin_dir.mkdir()
        self.gh_dir.mkdir()
        self._install_fake_gh()

    def _install_fake_gh(self):
        fake_gh = self.bin_dir / "gh"
        fake_gh.write_text(
            """#!/usr/bin/env python3
import json, os, pathlib, sys

gh_dir = pathlib.Path(os.environ["FAKE_GH_DIR"])
args = sys.argv[1:]
if args[:2] == ["pr", "view"]:
    pr = args[2]
    data = json.loads((gh_dir / f"pr-{pr}.json").read_text(encoding="utf-8"))
    if "--json" in args:
        fields = args[args.index("--json") + 1].split(",")
        out = {k: data.get(k) for k in fields}
        print(json.dumps(out))
    else:
        print(data.get("body", ""))
    sys.exit(0)
if args[:2] == ["pr", "comment"]:
    pr = args[2]
    path = gh_dir / f"pr-{pr}.json"
    data = json.loads(path.read_text(encoding="utf-8"))
    if "--body-file" in args:
        bf = args[args.index("--body-file") + 1]
        body = sys.stdin.read() if bf == "-" else pathlib.Path(bf).read_text(encoding="utf-8")
    else:
        body = args[args.index("--body") + 1]
    data.setdefault("comments", []).append({"body": body, "isMinimized": False})
    path.write_text(json.dumps(data), encoding="utf-8")
    sys.exit(0)
if args[:1] == ["api"]:
    print("{}")
    sys.exit(0)
sys.stderr.write(f"unexpected gh call: {args}\\n")
sys.exit(1)
""",
            encoding="utf-8",
        )
        fake_gh.chmod(fake_gh.stat().st_mode | stat.S_IXUSR)

    def _write_pr(self, number: int, title: str = "", labels: list[dict] | None = None, comments: list[dict] | None = None):
        pr_path = self.gh_dir / f"pr-{number}.json"
        pr_path.write_text(
            json.dumps(
                {
                    "number": number,
                    "headRefOid": HEAD_SHA,
                    "title": title,
                    "labels": labels or [],
                    "comments": comments or [],
                }
            ),
            encoding="utf-8",
        )
        return pr_path

    def _read_comments(self, number: int) -> list[dict]:
        data = json.loads((self.gh_dir / f"pr-{number}.json").read_text(encoding="utf-8"))
        return data.get("comments") or []

    def _run(self, *extra_args: str) -> subprocess.CompletedProcess:
        env = os.environ.copy()
        env["PATH"] = f"{self.bin_dir}:{env.get('PATH', '')}"
        env["FAKE_GH_DIR"] = str(self.gh_dir)
        return subprocess.run(
            ["bash", str(POST_VERDICT), *extra_args],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )

    def _base_args(self, pr: int, result: str = "PASS") -> list[str]:
        return [
            "--repo", "example/repo",
            "--pr", str(pr),
            "--result", result,
            "--head", HEAD_SHA,
            "--verifier", "ctx_verify",
            "--author", "ctx_author",
            "--agent", "claude",
            "--model", "opus",
        ]

    def test_help_documents_verify_this_flags(self):
        proc = self._run("--help")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for token in ("--claim", "--baseline", "--treatment", "--verify-result", "verify-this"):
            self.assertIn(token, proc.stdout)

    def test_print_formats_structured_verify_this_fields(self):
        proc = self._run(
            *self._base_args(1),
            "--command", "python3 -m unittest script/tests/test_verifier_tuneup_verify_this.py",
            "--claim", "Blank proof on bug-fix PR fails closed with exit 1",
            "--baseline", "Before fix: post-verdict exited 0 and posted PASS without evidence",
            "--treatment", "After fix: post-verdict exited 1 and posted 0 comments",
            "--print",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        self.assertEqual(
            lines[0],
            f"Verdict: PASS head={HEAD_SHA} verifier=ctx_verify author=ctx_author agent=claude model=opus",
        )
        self.assertIn("Claim: Blank proof on bug-fix PR fails closed with exit 1", proc.stdout)
        self.assertIn("Verify-This: VERIFIED", proc.stdout)
        self.assertIn("Baseline vs Treatment:", proc.stdout)
        self.assertIn("- Baseline: Before fix: post-verdict exited 0 and posted PASS without evidence", proc.stdout)
        self.assertIn("- Treatment: After fix: post-verdict exited 1 and posted 0 comments", proc.stdout)

    def test_print_rejects_empty_placeholder_and_bad_verify_result_flags(self):
        for flag in ("--claim", "--baseline", "--treatment"):
            for bad in ("", "   ", "TBD", "N/A", "none", "tests pass", "<before>", "...", "LGTM"):
                proc = self._run(*self._base_args(2), flag, bad, "--print")
                self.assertNotEqual(proc.returncode, 0, f"expected {flag}={bad!r} to fail")
                self.assertIn(flag, proc.stderr)

        bad_vr = self._run(*self._base_args(2), "--verify-result", "MAYBE", "--print")
        self.assertNotEqual(bad_vr.returncode, 0)
        self.assertIn("VERIFIED, NOT VERIFIED, or INCONCLUSIVE", bad_vr.stderr)

        for non_verified in ("NOT VERIFIED", "INCONCLUSIVE"):
            proc = self._run(*self._base_args(2, "PASS"), "--verify-result", non_verified, "--print")
            self.assertNotEqual(proc.returncode, 0, non_verified)
            self.assertIn("expected VERIFIED", proc.stderr)

        fail_ok = self._run(
            *self._base_args(2, "FAIL"),
            "--command", "pytest tests/test_bug.py",
            "--verify-result", "NOT VERIFIED",
            "--notes", "- [ ] fix nil check in handler",
            "--print",
        )
        self.assertEqual(fail_ok.returncode, 0, fail_ok.stderr)
        self.assertIn("Verify-This: NOT VERIFIED", fail_ok.stdout)

    def test_bugfix_pr_rejects_missing_blank_or_placeholder_evidence_and_posts_nothing(self):
        bugfix_cases = (
            (10, "fix(api): prevent duplicate charge", []),
            (11, "fix: guard nil pointer on startup", []),
            (12, "FIX(ui)!: stop crash on empty cart", []),
            (13, "chore: patch retry loop", [{"name": "bug"}]),
        )
        bad_notes_cases = (
            "",
            "   ",
            "tests pass",
            "Claim: TBD\nBaseline vs Treatment:\n- Baseline: failed\n- Treatment: passed",
            "Claim: Retry stops at 3\nBaseline vs Treatment:\n- Baseline: N/A\n- Treatment: stopped at 3 with exit 1",
            "Claim: Retry stops at 3\nBaseline vs Treatment:\n- Baseline: looped forever on 500\n- Treatment: tests pass",
            "Claim: Retry stops at 3\nBaseline vs Treatment:\n- Baseline: looped forever on 500",
            "Baseline vs Treatment:\n- Baseline: looped forever on 500\n- Treatment: stopped at 3 with exit 1",
            "```\nClaim: inside code fence only\nBaseline: before\nTreatment: after\n```",
            "Claim: Retry stops at 3\nBaseline vs Treatment:\n- Baseline: looped forever on 500\n- Treatment: still loops on 500\nNOT VERIFIED",
            "Claim: Retry stops at 3\nBaseline vs Treatment:\n- Baseline: looped forever on 500\n- Treatment: flaky timeout\nINCONCLUSIVE",
        )
        for pr_num, title, labels in bugfix_cases:
            self._write_pr(pr_num, title=title, labels=labels)
            proc = self._run(*self._base_args(pr_num, "PASS"))
            self.assertNotEqual(proc.returncode, 0, f"PR {pr_num} ({title}) without proof must fail")
            self.assertIn("verify-this", proc.stderr)
            self.assertEqual(self._read_comments(pr_num), [], f"PR {pr_num} must not receive a comment on failure")

        self._write_pr(14, title="fix(verdict): require verify-this proof")
        for bad_notes in bad_notes_cases:
            proc = self._run(*self._base_args(14, "PASS"), "--notes", bad_notes)
            self.assertNotEqual(proc.returncode, 0, f"expected failure for notes={bad_notes!r}")
            self.assertIn("verify-this", proc.stderr)
            self.assertEqual(self._read_comments(14), [], f"comment leaked for notes={bad_notes!r}")

    def test_bugfix_pr_accepts_structured_proof_via_flags_notes_or_mixed(self):
        # 1. Via CLI flags
        self._write_pr(20, title="fix(api): return 400 on blank email")
        proc = self._run(
            *self._base_args(20, "PASS"),
            "--command", "bun test api/signup.test.ts",
            "--claim", "Blank email returns HTTP 400 instead of 500",
            "--baseline", "Before fix: POST /signup with blank email returned HTTP 500",
            "--treatment", "After fix: POST /signup with blank email returned HTTP 400 email_required",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        comments = self._read_comments(20)
        self.assertEqual(len(comments), 1)
        body = comments[0]["body"]
        self.assertIn("Claim: Blank email returns HTTP 400 instead of 500", body)
        self.assertIn("Baseline vs Treatment:", body)
        self.assertIn("Verify-This: VERIFIED", body)

        # 2. Via structured --notes on bug-labeled PR
        self._write_pr(21, title="refactor(auth): tighten token check", labels=[{"name": "bug"}])
        notes = (
            "VERIFIED\n"
            "Claim: Expired refresh token is rejected with 401\n\n"
            "Baseline vs Treatment:\n"
            "- Baseline: expired token returned 200 and minted a session\n"
            "- Treatment: expired token returned 401 token_expired\n"
        )
        proc = self._run(*self._base_args(21, "PASS"), "--notes", notes)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(len(self._read_comments(21)), 1)

        # 3. Via inline baseline=..., treatment=... format in --notes
        self._write_pr(22, title="fix: clamp negative stock")
        inline_notes = (
            "Claim: Negative stock input clamps to 0\n"
            "Baseline vs Treatment:\n"
            "stock_count: baseline=-5 persisted to DB, treatment=0 persisted with warning, delta=+5\n"
        )
        proc = self._run(*self._base_args(22, "PASS"), "--notes", inline_notes)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(len(self._read_comments(22)), 1)

        # 4. Mixed: --claim flag plus Baseline vs Treatment in --notes, with PASS+NOTES
        self._write_pr(23, title="fix(ui): disable double submit")
        mixed_notes = (
            "Baseline vs Treatment:\n"
            "- Baseline: rapid double click sent 2 POST /orders requests\n"
            "- Treatment: rapid double click sent 1 POST /orders request\n\n"
            "## Notes\n"
            "- Follow up on aria-busy indicator in a separate issue.\n"
        )
        proc = self._run(
            *self._base_args(23, "PASS+NOTES"),
            "--claim", "Double click submits only one order",
            "--notes", mixed_notes,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(len(self._read_comments(23)), 1)

        # 5. FAIL on bug-fix PR still works with --command and - [ ] fix line
        self._write_pr(24, title="fix(api): broken patch")
        proc = self._run(
            *self._base_args(24, "FAIL"),
            "--command", "bun test api/signup.test.ts",
            "--notes", "- [ ] still returns HTTP 500 on empty string",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(len(self._read_comments(24)), 1)

    def test_non_bugfix_pr_remains_backwards_compatible(self):
        for pr_num, title, labels in (
            (30, "feat(ui): add dark theme toggle", []),
            (31, "docs: clarify fix workflow", []),
            (32, "fixture: seed demo data", [{"name": "enhancement"}]),
            (33, "", []),
        ):
            self._write_pr(pr_num, title=title, labels=labels)
            proc = self._run(*self._base_args(pr_num, "PASS"))
            self.assertEqual(proc.returncode, 0, f"non-bugfix PR {pr_num} ({title}) failed: {proc.stderr}")
            self.assertEqual(len(self._read_comments(pr_num)), 1)

    def test_markdown_wrapped_verify_result_rejected(self):
        self._write_pr(40, title="fix(verdict): reject markdown-wrapped non-verified outcomes")
        base_proof = (
            "Claim: Retry stops at 3 attempts\n"
            "Baseline vs Treatment:\n"
            "- Baseline: looped forever on HTTP 500\n"
            "- Treatment: stopped after 3 attempts with exit 1\n"
        )
        for bad_line in (
            "Verify-This: **NOT VERIFIED**",
            "Verify-This: __NOT VERIFIED__",
            "Verify-This: *NOT VERIFIED*",
            "Verify-This: _NOT VERIFIED_",
            "Verify-This: **INCONCLUSIVE**",
            "**Verify-This:** **NOT VERIFIED**",
            "*NOT VERIFIED*",
            "_INCONCLUSIVE_",
        ):
            proc = self._run(*self._base_args(40, "PASS"), "--notes", base_proof + bad_line + "\n")
            self.assertNotEqual(proc.returncode, 0, f"expected failure for {bad_line!r}")
            self.assertIn("expected VERIFIED", proc.stderr, bad_line)
            self.assertEqual(self._read_comments(40), [], f"comment leaked for {bad_line!r}")

        ok_proc = self._run(*self._base_args(40, "PASS"), "--notes", base_proof + "Verify-This: **VERIFIED**\n")
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stderr)
        self.assertEqual(len(self._read_comments(40)), 1)

    def test_non_verified_outcome_is_sticky_when_followed_by_verified(self):
        self._write_pr(41, title="fix(verdict): keep non-verified sticky")
        base_proof = (
            "Claim: Retry stops at 3 attempts\n"
            "Baseline vs Treatment:\n"
            "- Baseline: looped forever on HTTP 500\n"
            "- Treatment: stopped after 3 attempts with exit 1\n"
        )
        for tail in (
            "NOT VERIFIED\nVERIFIED\n",
            "INCONCLUSIVE\nVERIFIED\n",
            "Verify-This: NOT VERIFIED\nVerify-This: VERIFIED\n",
            "Verify-This: **INCONCLUSIVE**\nVERIFIED\n",
            "VERIFIED\nNOT VERIFIED\n",
        ):
            proc = self._run(*self._base_args(41, "PASS"), "--notes", base_proof + tail)
            self.assertNotEqual(proc.returncode, 0, f"expected failure for sticky case {tail!r}")
            self.assertIn("expected VERIFIED", proc.stderr, tail)
            self.assertEqual(self._read_comments(41), [], f"comment leaked for sticky case {tail!r}")

    def test_large_pr_json_does_not_hit_arg_max(self):
        # 1.5MB exceeds both Linux per-env 128KB limit and macOS 1MB ARG_MAX.
        big_comments = [{"body": "x" * 1_500_000, "isMinimized": False}]
        self._write_pr(42, title="fix(verdict): handle large PR payload", comments=big_comments)

        fail_proc = self._run(*self._base_args(42, "PASS"))
        self.assertNotEqual(fail_proc.returncode, 0)
        self.assertIn("verify-this", fail_proc.stderr)
        self.assertNotIn("Argument list too long", fail_proc.stderr)
        self.assertEqual(len(self._read_comments(42)), 1)

        ok_proc = self._run(
            *self._base_args(42, "PASS"),
            "--claim", "Large PR JSON passes without ARG_MAX failure",
            "--baseline", "Before fix: 1.5MB PR payload crashed with Argument list too long",
            "--treatment", "After fix: 1.5MB PR payload validated and posted cleanly",
        )
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stderr)
        self.assertEqual(len(self._read_comments(42)), 2)

    def test_short_numeric_and_cjk_evidence_accepted_while_placeholders_rejected(self):
        self._write_pr(43, title="fix(metrics): clamp error count to zero")
        num_proc = self._run(
            *self._base_args(43, "PASS"),
            "--claim", "Error count drops from 42 to 0",
            "--baseline", "42",
            "--treatment", "0",
        )
        self.assertEqual(num_proc.returncode, 0, num_proc.stderr)
        self.assertEqual(len(self._read_comments(43)), 1)

        self._write_pr(44, title="fix(i18n): allow CJK proof values")
        cjk_proc = self._run(
            *self._base_args(44, "PASS"),
            "--claim", "結帳狀態由失敗變為成功",
            "--baseline", "失敗",
            "--treatment", "成功",
        )
        self.assertEqual(cjk_proc.returncode, 0, cjk_proc.stderr)
        self.assertEqual(len(self._read_comments(44)), 1)

        self._write_pr(45, title="fix(verdict): keep rejecting placeholders")
        for bad in ("", "   ", "TBD", "N/A", "todo", "...", "placeholder", "x", "。。。"):
            proc = self._run(
                *self._base_args(45, "PASS"),
                "--claim", "Placeholder rejection stays active",
                "--baseline", bad,
                "--treatment", "0",
            )
            self.assertNotEqual(proc.returncode, 0, f"expected placeholder {bad!r} to fail")
            self.assertIn("--baseline", proc.stderr)
            self.assertEqual(self._read_comments(45), [])

    def test_unchecked_paths_error_names_all_checked_flags(self):
        checks_comment = {
            "body": f"Checks: PASS head={HEAD_SHA}\n\nUnchecked paths: web/e2e/checkout.spec.ts\n",
            "isMinimized": False,
        }
        self._write_pr(46, title="fix(checkout): guard submit", comments=[checks_comment])
        proc = self._run(
            *self._base_args(46, "PASS"),
            "--claim", "Checkout submits once",
            "--baseline", "Before fix: double submit created 2 orders",
            "--treatment", "After fix: double submit created 1 order",
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("Unchecked paths", proc.stderr)
        for flag in ("--notes", "--claim", "--baseline", "--treatment"):
            self.assertIn(flag, proc.stderr)
        self.assertIn("web/e2e/checkout.spec.ts", proc.stderr)
        self.assertEqual(len(self._read_comments(46)), 1)

        ok_proc = self._run(
            *self._base_args(46, "PASS"),
            "--claim", "Checkout submits once",
            "--baseline", "Before fix: double submit created 2 orders",
            "--treatment", "After fix: web/e2e/checkout.spec.ts passed with 1 order",
        )
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stderr)
        self.assertEqual(len(self._read_comments(46)), 2)


if __name__ == "__main__":
    unittest.main()
