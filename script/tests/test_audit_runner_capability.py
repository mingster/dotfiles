"""Offline tests for script/lib/audit_runner_capability.py and its team-audit.sh wiring (#2849)."""
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "script" / "lib" / "audit_runner_capability.py"
NOW = "2026-12-22T12:00:00Z"
SKIP = "src/a.test.tsx (Playwright browser unavailable; rerun on browser host)"
# What playwright-core throws at launch when the pinned browser is not installed.
BROWSER = "error: browserType.launch: Executable doesn't exist at /ms-playwright/chromium-1260/chrome-linux/chrome"
LINUX = "Checklist: abc  /home/me/_checks/.agents/head-checks.conf"
MAC = "Checklist: abc  /Users/me/_checks/.agents/head-checks.conf"

# Serves $GH_COMMENTS for the comments API. A missing file is an API failure. Everything else is an empty list.
FAKE_GH = """#!/bin/sh
case "$*" in
  *issues/comments*) cat "$GH_COMMENTS" 2>/dev/null || { echo 'gh: Server Error (HTTP 502)' >&2; exit 1; } ;;
  *) echo '[]' ;;
esac
"""


def comment(pr, *lines, result="FAIL", at="2026-12-22T10:00:00Z", kind="pull"):
    return {"html_url": f"https://github.com/acme/app/{kind}/{pr}#issuecomment-{pr}", "created_at": at,
            "body": "\n".join([f"Checks: {result} head=abc main=def", "", *lines])}


class RunnerCapabilityTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = pathlib.Path(tmp.name)
        self.comments = self.tmp / "comments.json"
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        gh = self.bin / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}", GH_COMMENTS=str(self.comments))

    def run_check(self, *pages, repos=("acme/app",)):
        if pages:
            self.comments.write_text(json.dumps(pages))
        args = [arg for repo in repos for arg in ("--repo", repo)]
        proc = subprocess.run([sys.executable, str(SCRIPT), *args, "--now", NOW],
                              env=self.env, capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def test_two_failures_across_pages_are_one_finding(self):
        out = self.run_check([comment(1, BROWSER, LINUX)], [comment(2, BROWSER, MAC)])
        self.assertEqual(out, "F\tacme/app: 2 head-checks runs failed with runner capability mismatch in 24h "
                              "(playwright-browser; hosts linux 1, mac 1; PRs #2, #1)\n")

    def test_zero_or_one_failure_is_silent(self):
        self.assertEqual(self.run_check([]), "")
        self.assertEqual(self.run_check([comment(1, BROWSER)]), "")

    def test_failures_older_than_24h_are_ignored(self):
        old = comment(2, BROWSER, at="2026-12-21T11:59:59Z")
        self.assertEqual(self.run_check([comment(1, BROWSER), old]), "")
        edge = comment(2, BROWSER, at="2026-12-21T12:00:00Z")
        self.assertIn("2 head-checks runs", self.run_check([comment(1, BROWSER), edge]))

    def test_only_failed_receipts_on_prs_that_report_the_skip_count(self):
        quoted = f"Result: exit 1; see '{SKIP}'"
        self.assertEqual(self.run_check([
            comment(1, BROWSER),
            comment(2, BROWSER, result="PASS"),
            comment(3, quoted),
            comment(4, BROWSER, kind="issues"),
            comment(5, "Result: exit 1; remaining checks stopped"),
        ]), "")

    def test_skipped_browser_tests_are_not_a_failure_cause(self):
        note = ("Skipped, not failed: the unchecked paths above did not run, so they did not cause this FAIL. "
                "See the Result line that is not exit 0.")
        for name, lines in (
            ("Unchecked paths", [f"Unchecked paths: {SKIP}"]),
            ("UNCHECKED", [f"UNCHECKED: {SKIP}"]),
            ("Skipped, not failed", [f"Unchecked paths: {SKIP}", "", note]),
        ):
            with self.subTest(name):
                body = [*lines, "Command: bun test", "(fail) adds tax", "Result: exit 1; remaining checks stopped"]
                self.assertEqual(self.run_check([comment(1, *body), comment(2, *body)]), "")

    def test_failing_step_without_a_browser_is_counted(self):
        skip = f"Unchecked paths: {SKIP}"
        passed = ["Command: bun run lint", "Result: exit 0", "Duration: 3s"]
        failed = "Result: exit 1; remaining checks stopped"
        full = comment(1, skip, *passed, "Command: bun test", BROWSER, failed)
        # A receipt cut to fit prints the failing Result first, away from the output of its step.
        cut = comment(2, failed, skip, *passed, "Command: bun test", BROWSER)
        self.assertIn("2 head-checks runs failed with runner capability mismatch in 24h (playwright-browser;",
                      self.run_check([full, cut]))

    def test_browser_error_printed_by_a_passed_step_is_not_counted(self):
        body = ["Command: bun test", BROWSER, "Result: exit 0", "Command: bun run lint",
                "Result: exit 1; remaining checks stopped"]
        self.assertEqual(self.run_check([comment(1, *body), comment(2, *body)]), "")

    def test_each_other_mismatch_is_detected(self):
        for name, line in (
            ("missing-tool", "SKIPPED: a.test.sh (needs flock, not on this host; rerun on a host that has it)"),
            ("database-host", "Result: host fault; this host has no reachable local Postgres (probe: pg_isready)"),
            ("runner-os", "bash: line 1: xcodebuild: command not found"),
        ):
            with self.subTest(name):
                self.assertIn(f"({name};", self.run_check([comment(1, line), comment(2, line)]))

    def test_different_patterns_do_not_add_up(self):
        self.assertEqual(self.run_check([comment(1, BROWSER), comment(2, "xcrun: not found")]), "")

    def test_api_failure_and_bad_payload_warn_per_repo(self):
        out = self.run_check(repos=("acme/app", "acme/two"))
        self.assertEqual(re.findall(r"^W\t(\S+): .*HTTP 502", out, re.M), ["acme/app", "acme/two"])
        self.comments.write_text('{"message": "nope"}')
        self.assertRegex(self.run_check(), r"^W\tacme/app: could not read PR comments \(unexpected API response")

    def test_missing_gh_warns(self):
        self.env["PATH"] = str(self.tmp / "empty")
        self.assertRegex(self.run_check(), r"^W\tacme/app: could not read PR comments")

    # team-audit.sh wiring, on a minimal dotfiles tree.
    def audit(self, mode, *extra, **env):
        dot = self.tmp / "dot"
        (dot / "templates" / "agent-team").mkdir(parents=True, exist_ok=True)
        clean = self.tmp / "clean.json"
        clean.write_text("{}")
        proc = subprocess.run(
            ["bash", str(ROOT / "script" / "team-audit.sh"), mode, *extra, "--now", NOW, str(dot)],
            env=dict(self.env, DOTFILES=str(dot), TEAM_AUDIT_LOG=str(self.tmp / "none.tsv"),
                     TEAM_AUDIT_AUTO_FILE_STATE=str(self.tmp / "state.json"),
                     TEAM_AUDIT_SLA_SNAPSHOT=str(clean), TEAM_AUDIT_CI_PERF_SNAPSHOT=str(clean),
                     TIER0_AUDIT_LOG=str(self.tmp / "tier0.tsv"), **env),
            capture_output=True, text=True, check=False)
        return proc.stdout + proc.stderr

    def test_team_audit_check_prints_finding(self):
        self.comments.write_text(json.dumps([[comment(1, BROWSER), comment(2, BROWSER)]]))
        self.assertIn("FINDING runner-capability: mingster/dotfiles: 2 head-checks runs failed with runner "
                      "capability mismatch in 24h (", self.audit("--check"))

    def test_team_audit_check_warns_and_finishes_on_api_failure(self):
        out = self.audit("--check")
        self.assertIn("WARN runner-capability: mingster/dotfiles: could not read PR comments", out)
        self.assertNotIn("FINDING runner-capability", out)
        self.assertRegex(out.splitlines()[-1], r"^team-audit: ")

    def test_team_audit_check_skips_live_call_when_told(self):
        out = self.audit("--check", TEAM_AUDIT_SKIP_LIVE_CHECKS="1")
        self.assertIn("WARN runner-capability: skipped", out)

    def test_auto_file_fingerprint_does_not_change_with_the_count(self):
        want = "AUTO-FILE DRY-RUN FILE runner-capability:playwright-browser-mingster-dotfiles: "
        for count in (2, 3):
            with self.subTest(count):
                self.comments.write_text(json.dumps([[comment(n, BROWSER) for n in range(count)]]))
                self.assertIn(want, self.audit("--auto-file", "--dry-run"))


if __name__ == "__main__":
    unittest.main()
