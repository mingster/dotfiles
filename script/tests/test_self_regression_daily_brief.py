"""Offline tests for script/self-regression-daily-brief.py and its daily precheck wiring (#2850).

Each test runs the real script in a temp HOME, with fake `gh` and `orca` commands first on PATH.
"""
from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "script" / "self-regression-daily-brief.py"
PRECHECK = ROOT / "script" / "automation-precheck-team-audit-daily.sh"
NOW = dt.datetime.now(dt.timezone.utc)

FAKE_GH = """#!{python}
import json, os, sys
args = sys.argv[1:]
repo = args[args.index("--repo") + 1]
data = json.load(open(os.environ["FAKE_GH_DATA"]))
if repo in data.get("fail", []) or repo in data.get("fail " + args[0] + " " + args[args.index("--state") + 1], []):
    sys.exit("HTTP 401: Bad credentials")
print(json.dumps(data.get(repo, {{}}).get(args[0] + " " + args[args.index("--state") + 1], [])))
"""
FAKE_ORCA = """#!{python}
import json, os, sys
if os.environ.get("FAKE_ORCA_FAIL"):
    sys.exit("run_not_found")
json.dump(sys.argv[1:], open(os.environ["FAKE_ORCA_CALL"], "w"))
"""
FAKE_AUDIT = """#!/usr/bin/env bash
cat "$FAKE_AUDIT_OUT"
exit "${{FAKE_AUDIT_EXIT:-0}}"
"""
# Prints its findings, then hangs with a child that ignores TERM and holds the output open.
HUNG_AUDIT = """#!/usr/bin/env bash
cat "$FAKE_AUDIT_OUT"
echo "budget=$TEAM_AUDIT_TIME_BUDGET_S"
echo $$ >"$HOME/audit.pid"
bash -c 'trap "" TERM; echo $$ >"$HOME/child.pid"; while :; do sleep 1; done'
"""

CLEAN = "team-audit: clean\n## Auto-file summary (x, repo=o/r, dry_run=no)\nAUTO-FILE CLEAN: no actionable findings\n"
BUSY = """\
FINDING pipeline-sla: cold_review (P0): Cold review metrics=p50 9m
FINDING ci-perf: shellcheck_p95 breach (P1): 40s
FINDING ci-perf: single_test_file_outlier breach (P2): 120s
FINDING sync: skill drift
WARN labels: skipped
team-audit: 4 finding(s)
## Auto-file summary (x, repo=o/r, dry_run=no)
AUTO-FILE FILED pipeline-sla:cold_review: https://example.test/home/issues/7 (labels=P0,ready-for-agent, strike 1/2)
AUTO-FILE RATE-CAP ci-perf:shellcheck_p95: skipped (24h cap 2/2 reached)
AUTO-FILE COOLDOWN ci-perf:single: closed at 2026-01-01T00:00:00Z (24h cooldown active)
AUTO-FILE DIGEST-ONLY sync (sync:skill): skill drift (needs-elon)
AUTO-FILE DEDUP agent-guide:a: already open as #5
AUTO-FILE REFUSED agent-guide:b: brief-lint failed (no Files)
"""


def ago(hours):
    return (NOW - dt.timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ")


def issue(number, title, hours=100, label="P2", repo="home"):
    return {"number": number, "title": title, "url": f"https://example.test/{repo}/issues/{number}",
            "createdAt": ago(hours), "labels": [{"name": label}, {"name": "size:S"}]}


def pull(number, title, hours=2, closes=()):
    return {"number": number, "title": title, "url": f"https://example.test/pull/{number}", "mergedAt": ago(hours),
            "closingIssuesReferences": [{"url": url} for url in closes]}


class DailyBriefTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = pathlib.Path(temp.name)
        self.state = self.home / ".local/state/agent-team"
        self.latest = self.state / "self-regression-daily.md"
        self.call = self.home / "orca-call.json"
        (self.home / "bin").mkdir()
        for name, body in (("gh", FAKE_GH), ("orca", FAKE_ORCA)):
            self.executable(self.home / "bin" / name, body)
        self.env = {"HOME": str(self.home), "PATH": f"{self.home / 'bin'}:{os.environ['PATH']}",
                    "FAKE_GH_DATA": str(self.home / "gh.json"), "FAKE_ORCA_CALL": str(self.call),
                    "FLEET_WATCH_CONFIG": str(self.home / "fleet.json")}
        self.configure({"runs": [{"id": "run_1", "terminal": "term_1"}], "pr_watch": {"repos": ["example-org/app"]}})
        self.github({})

    def executable(self, path, body):
        path.write_text(body.format(python=sys.executable))
        path.chmod(0o755)

    def configure(self, config):
        (self.home / "fleet.json").write_text(json.dumps(config))

    def github(self, data):
        (self.home / "gh.json").write_text(json.dumps(data))

    def brief(self, audit, audit_exit=0, **env):
        proc = subprocess.run([sys.executable, str(SCRIPT), "--audit-exit", str(audit_exit)], input=audit,
                              capture_output=True, text=True, env={**self.env, **env}, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.stdout = proc.stdout.strip()
        return self.latest.read_text() if self.latest.is_file() else ""

    def section(self, text, heading):
        """Body of the `## heading...` section."""
        for part in text.split("\n## ")[1:]:
            if part.startswith(heading):
                return part
        self.fail(f"no section {heading!r} in:\n{text}")

    def test_findings_are_grouped_by_check_and_severity(self):
        text = self.brief(BUSY)
        found = self.section(text, "Findings today")
        self.assertTrue(found.startswith("Findings today: 4 findings\n"))
        headings = [line for line in found.splitlines() if line.startswith("### ")]
        self.assertEqual(headings, ["### pipeline-sla (P0): 1", "### ci-perf (P1): 1", "### sync (P1): 1",
                                    "### ci-perf (P2): 1", "### Checks with warnings: 1"])
        self.assertIn("- labels: skipped", found)
        self.assertNotIn("Degraded mode", text)

    def test_every_suppressed_item_is_listed_with_its_reason(self):
        held = self.section(self.brief(BUSY), "Suppressed")
        self.assertTrue(held.startswith("Suppressed, no issue filed: 5\n"))
        for line in ("- `rate_cap` ci-perf:shellcheck_p95: skipped (24h cap 2/2 reached)", "- `cooldown` ci-perf:single",
                     "- `digest_only` sync (sync:skill): skill drift", "- `dedup` agent-guide:a", "- `refused` agent-guide:b"):
            self.assertIn(line, held)

    def test_filed_issues_come_from_the_audit_and_github_without_repeats(self):
        self.github({"mingster/dotfiles": {
            "issue open": [issue(7, "pipeline-sla: cold_review breach", hours=1), issue(70, "team-audit: sync a", hours=3),
                           issue(8, "team-audit: sync old", hours=30)],
            "issue closed": [issue(9, "team-audit: sync closed today", hours=5)]}})
        filed = self.section(self.brief(BUSY), "Issues auto-filed")
        self.assertTrue(filed.startswith("Issues auto-filed today: 3\n"))
        self.assertEqual(filed.count("issues/7 "), 1)
        self.assertIn("mingster/dotfiles#70", filed)
        self.assertIn("mingster/dotfiles#9", filed)

    def test_merged_prs_cover_configured_repos_and_only_self_regression_work(self):
        self.github({
            "mingster/dotfiles": {
                "issue closed": [issue(9, "team-audit: ci-perf slow")],
                "pr merged": [pull(1, "feat(audit): add a check"), pull(2, "guard(ship): allowlist"),
                              pull(3, "fix(ci): trim team.md under its ratchet"), pull(4, "feat(audit): old", hours=30),
                              pull(5, "fix(ci): split a shard", closes=["https://example.test/home/issues/9"])]},
            "example-org/app": {"pr merged": [
                pull(6, "test(sla): self-regression suite"), pull(11, "fix(booking): guard against null"),
                pull(12, "feat(audit-log): export"), pull(13, "docs: audit trail wording")]}})
        merged = self.section(self.brief(CLEAN), "Self-regression PRs")
        self.assertTrue(merged.startswith("Self-regression PRs merged: 5\n"), merged)
        for number in (1, 2, 3, 5, 6):
            self.assertIn(f"/pull/{number})", merged)
        self.assertIn("[example-org/app#6]", merged)

    def test_backlog_counts_all_and_shows_the_top_five_by_priority_then_age(self):
        rows = [issue(20 + n, f"team-audit: sync {n}", hours=100 + n) for n in range(5)]
        rows += [issue(30, "pipeline-sla: cold_review breach", label="P0"), issue(31, "team-audit: x", label="none"),
                 issue(32, "feat(shop): coupons", label="P0")]
        self.github({"mingster/dotfiles": {"issue open": rows}})
        backlog = self.section(self.brief(CLEAN), "Open self-regression backlog")
        self.assertTrue(backlog.startswith("Open self-regression backlog: 7\n"))
        shown = [line.split("#")[1].split("]")[0] for line in backlog.splitlines() if line.startswith("- ")]
        self.assertEqual(shown, ["30", "24", "23", "22", "21"])

    def test_latest_and_dated_copy_match(self):
        text = self.brief(CLEAN)
        dated = list((self.state / "self-regression-briefs").iterdir())
        self.assertEqual([path.read_text() for path in dated], [text])
        self.assertRegex(dated[0].name, r"^\d{4}-\d\d-\d\d\.md$")

    def test_notice_goes_to_the_coordinator_run_with_the_brief_path(self):
        text = self.brief(BUSY)
        call = json.loads(self.call.read_text())
        option = dict(zip(call[2::2], call[3::2]))
        self.assertEqual(call[:2], ["orchestration", "send"])
        self.assertEqual((option["--to"], option["--run"], option["--from"], option["--type"]),
                         ("run:run_1", "run_1", "term_1", "status"))
        self.assertIn("Findings: 4 findings.", option["--body"])
        self.assertIn("rate_cap 1", option["--body"])
        self.assertIn(f"Full brief: {self.latest}", option["--body"])
        self.assertIn("Coordinator notice: sent to run:run_1.", text)
        self.assertEqual(self.stdout, f"brief={self.latest} notice=sent")

    def test_clean_day_says_zero_findings(self):
        text = self.brief(CLEAN)
        self.assertIn("## Findings today: 0 findings\n\n0 findings.", text)
        self.assertIn("## Open self-regression backlog: 0\n", text)
        self.assertNotIn("Degraded mode", text)

    def test_gh_failure_reads_as_unknown_not_zero(self):
        self.github({"fail": ["mingster/dotfiles", "example-org/app"]})
        text = self.brief(BUSY)
        self.assertIn("gh: mingster/dotfiles was not read (HTTP 401: Bad credentials).", self.section(text, "Degraded mode"))
        self.assertIn("## Self-regression PRs merged: unknown\n\nUnknown, gh could not be read.", text)
        self.assertIn("## Open self-regression backlog: unknown\n", text)
        self.assertIn("issues/7 ", self.section(text, "Issues auto-filed"))

    def test_filed_count_is_never_a_plain_number_when_gh_was_not_read(self):
        self.github({"fail": ["mingster/dotfiles", "example-org/app"]})
        self.assertIn("## Issues auto-filed today: unknown\n", self.brief(CLEAN))
        self.assertIn("Issues auto-filed: unknown.", self.call.read_text())
        self.assertIn("## Issues auto-filed today: at least ", self.brief(BUSY))
        self.github({"fail": ["example-org/app"]})
        self.assertIn("## Issues auto-filed today: at least 0\n", self.brief(CLEAN))

    def test_one_unread_repo_makes_the_counts_a_minimum(self):
        self.github({"fail": ["example-org/app"], "mingster/dotfiles": {"issue open": [issue(1, "team-audit: sync a")]}})
        self.assertIn("## Open self-regression backlog: at least 1\n", self.brief(CLEAN))

    def test_missing_gh_command_is_degraded(self):
        (self.home / "bin/gh").unlink()
        text = self.brief(CLEAN, PATH=str(self.home / "bin"))
        self.assertIn("backlog: unknown", text)

    def test_no_active_run_still_writes_the_brief(self):
        self.configure({"runs": []})
        text = self.brief(CLEAN)
        self.assertIn("no active coordinator run is configured", self.section(text, "Degraded mode"))
        self.assertFalse(self.call.exists())
        self.assertEqual(self.stdout, f"brief={self.latest} notice=skipped")

    def test_orca_failure_still_writes_the_brief(self):
        text = self.brief(CLEAN, FAKE_ORCA_FAIL="1")
        self.assertIn("not sent, orca exit 1: run_not_found", self.section(text, "Degraded mode"))
        self.assertEqual(self.stdout, f"brief={self.latest} notice=failed")

    def test_unreadable_config_is_degraded(self):
        (self.home / "fleet.json").write_text("{")
        self.assertIn("Only mingster/dotfiles was read.", self.section(self.brief(CLEAN), "Degraded mode"))

    def test_unfinished_audit_never_reads_as_clean(self):
        for output, code in (("bash: team-audit.sh: No such file\n", 127), ("", 0), (CLEAN, 2)):
            with self.subTest(code=code, output=output):
                text = self.brief(output, audit_exit=code)
                self.assertIn("## Findings today: 0 findings, audit incomplete\n", text)
                self.assertIn("this is not a clean result", text)
                self.assertIn(f"did not finish (exit {code})", self.section(text, "Degraded mode"))

    def test_capacity_section_states_the_target_and_ready_work(self):
        ready = [{**issue(40 + n, f"feat: unit {n}"), "body": f"## Allowed files\n- src/unit_{n}.py\n- changelog.d/\n",
                  "labels": [{"name": "ready-for-agent"}]} for n in range(15)]
        self.github({"mingster/dotfiles": {"issue open": ready}})
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("fill every free fleet slot", cap)
        self.assertIn('`target_workers: "auto"`, `max_workers: "auto"`', cap)
        self.assertNotRegex(cap, r"\d+ to \d+ (?:concurrent workers|builders)")
        self.assertIn("Ready work: 15 open ready-for-agent issues, which meets the floor.", cap)
        self.assertIn("Unlabeled open issues: 0.", cap)
        self.assertIn("Bottlenecks: 0\n\nNone seen.", cap)
        self.assertIn("dispatches a fix for each bottleneck", cap)

    def test_bottlenecks_carry_evidence_and_a_fix(self):
        audit = BUSY.replace("WARN labels: skipped", "WARN fleet-disk: LOW_DISK hostA 4 GB free\n"
                             "FINDING pipeline-sla: pr_cycle_time breach (P1): p50 3h") + "FINDING pr-review: timeout after 600s\n"
        self.github({"example-org/app": {"pr open": [
            {"number": 41, "title": "feat: x", "url": "https://example.test/pull/41", "headRefName": "dev/41",
             "mergeable": "CONFLICTING"},
            {"number": 42, "title": "feat: y", "url": "https://example.test/pull/42", "headRefName": "dev/42",
             "mergeable": "MERGEABLE"}]}})
        text = self.brief(audit)
        cap = self.section(text, "Fleet capacity and bottlenecks")
        names = [line.split("`")[1] for line in cap.splitlines() if line.startswith("- `")]
        self.assertEqual(names, ["pr_cycle_time", "single_test_file_outlier", "pr_review_slow", "disk_headroom",
                                 "backlog_floor", "conflicting_pr"])
        self.assertIn("[example-org/app#41](https://example.test/pull/41) feat: x on `dev/41`", cap)
        self.assertNotIn("#42", cap)
        self.assertIn("Fix: tell its builder to merge origin/main", cap)
        self.assertIn("0 open ready-for-agent issues, floor 15", cap)
        self.assertIn("Fleet bottlenecks: 6.", self.call.read_text())

    def test_partial_read_never_claims_the_backlog_floor_was_missed(self):
        self.github({"fail": ["example-org/app"],
                     "mingster/dotfiles": {"issue open": [{**issue(40, "feat: a"), "body": "## Allowed files\n- src/a.py\n",
                                                           "labels": [{"name": "ready-for-agent"}]}]}})
        text = self.brief(CLEAN)
        cap = self.section(text, "Fleet capacity and bottlenecks")
        self.assertIn("Ready work: at least 1 open ready-for-agent issues. The floor cannot be checked until every repo "
                      "is read (1 of 2 read).", cap)
        self.assertIn("Unlabeled open issues: at least 0 (1 of 2 repos read).", cap)
        self.assertNotIn("Unlabeled open issues: 0.", cap)
        self.assertNotIn("under the floor", cap)
        self.assertNotIn("backlog_floor", cap)
        self.assertIn("Fleet bottlenecks: 0.", self.call.read_text())

    def test_capacity_section_degrades_when_gh_fails(self):
        self.github({"fail": ["mingster/dotfiles", "example-org/app"]})
        cap = self.section(self.brief("", audit_exit=1), "Fleet capacity and bottlenecks")
        self.assertIn("Ready work: unknown, gh could not be read.", cap)
        self.assertIn("Conflicting PRs: unknown", cap)
        self.assertIn("None seen, but the audit did not finish.", cap)
        self.assertEqual(self.stdout, f"brief={self.latest} notice=sent")

    def test_open_pr_failure_is_a_note_and_keeps_the_repo_counts(self):
        self.github({"fail pr open": ["mingster/dotfiles"], "mingster/dotfiles": {"issue open": [issue(1, "team-audit: a")]}})
        text = self.brief(CLEAN)
        self.assertIn("open PRs in mingster/dotfiles were not read for conflicts", self.section(text, "Degraded mode"))
        self.assertIn("## Open self-regression backlog: 1\n", text)

    def test_unwritable_state_folder_exits_zero_and_sends_nothing(self):
        self.state.parent.mkdir(parents=True)
        self.state.write_text("a file where the folder should be")
        self.brief(CLEAN)
        self.assertEqual(self.stdout, "brief=unsaved")
        self.assertFalse(self.call.exists())

    def precheck(self, brief_script, audit=CLEAN, audit_exit=0, audit_script=FAKE_AUDIT, **env):
        """Run the real precheck against a dotfiles tree with a stub audit. Return (exit code, summary, log)."""
        tree = self.home / "dotfiles"
        (tree / "script").mkdir(parents=True)
        self.executable(tree / "script/team-audit.sh", audit_script)
        (self.home / "audit.txt").write_text(audit)
        target = tree / "script/self-regression-daily-brief.py"
        if isinstance(brief_script, pathlib.Path):
            target.symlink_to(brief_script)
        elif brief_script:
            target.write_text(brief_script)
        summary, log = self.home / "summary.txt", self.home / "daily.log"
        proc = subprocess.run(["bash", str(PRECHECK)], capture_output=True, text=True, timeout=60, env={
            **self.env, "DOTFILES": str(tree), "TEAM_AUDIT_DAILY_LOG": str(log), "FAKE_AUDIT_EXIT": str(audit_exit),
            "FAKE_AUDIT_OUT": str(self.home / "audit.txt"), "AUTOMATION_TRACE_SUMMARY_FILE": str(summary),
            **env})
        return proc.returncode, summary.read_text().strip(), log.read_text()

    def test_precheck_puts_the_brief_path_in_the_trace_summary(self):
        code, summary, _ = self.precheck(SCRIPT, BUSY)
        self.assertEqual(code, 0)
        self.assertTrue(summary.startswith("findings=4 filed=1 "), summary)
        self.assertTrue(summary.endswith(f" brief={self.latest} notice=sent"), summary)
        self.assertIn("4 findings", self.latest.read_text())

    def test_precheck_passes_the_audit_exit_code_on(self):
        code, summary, _ = self.precheck(SCRIPT, "", 2)
        self.assertEqual(code, 0)
        self.assertTrue(summary.startswith("team-audit findings (exit 2): "), summary)
        self.assertIn("did not finish (exit 2)", self.latest.read_text())

    def test_an_audit_over_its_time_budget_is_stopped_and_the_brief_is_still_delivered(self):
        start = time.monotonic()
        code, summary, log = self.precheck(SCRIPT, BUSY, audit_script=HUNG_AUDIT, TEAM_AUDIT_TIME_BUDGET_S="3")
        self.assertLess(time.monotonic() - start, 40)
        self.assertEqual(code, 0)
        text = self.latest.read_text()
        self.assertIn("incomplete (audit time limit reached)", text)
        self.assertIn("## Findings today: 4 findings, audit incomplete\n", text)  # printed before the stop, so kept
        self.assertIn("did not finish (exit 124)", self.section(text, "Degraded mode"))
        self.assertIn("audit incomplete", self.call.read_text())
        self.assertTrue(summary.startswith("team-audit findings (exit 124): findings=4 "), summary)
        self.assertTrue(summary.endswith(f" brief={self.latest} notice=sent"), summary)
        self.assertIn("WARN team-audit: incomplete (audit time limit reached)", log)
        for name in ("audit.pid", "child.pid"):
            with self.assertRaises(ProcessLookupError, msg=f"{name} is still running"):
                os.kill(int((self.home / name).read_text()), 0)

    def test_an_audit_that_dropped_a_check_marks_the_brief_as_time_limited(self):
        self.precheck(SCRIPT, "WARN ci-perf: timed out, so its findings are missing\n" + CLEAN, 124)
        self.assertIn("- team-audit: incomplete (audit time limit reached)", self.latest.read_text())

    def test_a_finished_audit_is_never_marked_as_time_limited(self):
        self.precheck(SCRIPT, BUSY)
        self.assertNotIn("time limit reached", self.latest.read_text())

    def test_the_audit_budget_never_goes_past_the_default(self):
        for value in ("", "0", "900", "99999", "ten"):
            with self.subTest(value=value):
                _, _, log = self.precheck(None, audit_script='#!/usr/bin/env bash\necho "budget=$TEAM_AUDIT_TIME_BUDGET_S"\n',
                                          TEAM_AUDIT_TIME_BUDGET_S=value)
                self.assertIn("\nbudget=480\n", log)
                shutil.rmtree(self.home / "dotfiles")
                (self.home / "daily.log").unlink()

    def test_precheck_survives_a_crashing_brief(self):
        code, summary, log = self.precheck("raise SystemExit('boom')\n")
        self.assertEqual(code, 0)
        self.assertEqual(summary, "clean: findings=0 filed=0 escalated=0 digest=0 warns=0 brief=failed")
        self.assertIn("boom", log)

    def test_precheck_without_the_brief_script_keeps_its_summary(self):
        code, summary, log = self.precheck(None)
        self.assertEqual(code, 0)
        self.assertEqual(summary, "clean: findings=0 filed=0 escalated=0 digest=0 warns=0")
        self.assertIn("brief=missing", log)

    def test_reports_open_prs_over_60m_and_median_p90_close_times(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.github({
            "mingster/dotfiles": {
                "pr open": [
                    {"number": 501, "title": "stale pr", "url": "https://example.test/pull/501",
                     "headRefName": "dev/501", "mergeable": "MERGEABLE", "createdAt": mins_ago(125), "isDraft": False},
                    {"number": 502, "title": "draft stale pr", "url": "https://example.test/pull/502",
                     "headRefName": "dev/502", "mergeable": "MERGEABLE", "createdAt": mins_ago(180), "isDraft": True},
                    {"number": 503, "title": "fresh pr", "url": "https://example.test/pull/503",
                     "headRefName": "dev/503", "mergeable": "MERGEABLE", "createdAt": mins_ago(30), "isDraft": False},
                ],
                "pr merged": [
                    {"number": 601, "title": "m1", "url": "https://example.test/pull/601",
                     "createdAt": mins_ago(100), "mergedAt": mins_ago(80), "closingIssuesReferences": []},
                    {"number": 602, "title": "m2", "url": "https://example.test/pull/602",
                     "createdAt": mins_ago(100), "mergedAt": mins_ago(60), "closingIssuesReferences": []},
                    {"number": 603, "title": "m3", "url": "https://example.test/pull/603",
                     "createdAt": mins_ago(200), "mergedAt": mins_ago(100), "closingIssuesReferences": []},
                ],
            },
        })
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("PR time-to-close (24h): median 40m, P90 100m (n=3).", cap)
        self.assertIn("Open PRs > 60m: 1.", cap)
        self.assertIn("[mingster/dotfiles#501](https://example.test/pull/501) stale pr (125m open)", cap)
        self.assertNotIn("#502", cap)
        self.assertNotIn("#503", cap)

    def test_disjoint_startable_supply_and_unlabeled_issues_alert(self):
        opened = [
            # 3 issues on same file -> collapse to 1
            {**issue(1, "feat: shared a"), "body": "## Allowed files\n- src/shared.py\n- changelog.d/\n", "labels": [{"name": "ready-for-agent"}]},
            {**issue(2, "feat: shared b"), "body": "## Allowed files\n- src/shared.py\n- changelog.d/\n", "labels": [{"name": "ready-for-agent"}]},
            {**issue(3, "feat: shared c"), "body": "## Allowed files\n- src/shared.py\n", "labels": [{"name": "ready-for-agent"}]},
            # 1 blocked by open PR file, 1 blocked by claimed issue, 1 disjoint -> total ready = 2 (< 15)
            {**issue(4, "feat: pr blocked"), "body": "## Allowed files\n- src/pr_file.py\n", "labels": [{"name": "ready-for-agent"}]},
            {**issue(5, "feat: claimed blocked"), "body": "## Allowed files\n- src/claimed.py\n", "labels": [{"name": "ready-for-agent"}]},
            {**issue(6, "feat: unique"), "body": "## Allowed files\n- src/unique.py\n- changelog.d/\n", "labels": [{"name": "ready-for-agent"}]},
            {**issue(7, "feat: claimed"), "body": "## Allowed files\n- src/claimed.py\n", "labels": [{"name": "status:\u9032\u884c\u4e2d"}]},
            # Unlabeled open issues (no workflow state label) -> MUST be flagged!
            {**issue(18079, "P0 bug no state", label="P0"), "labels": [{"name": "P0"}, {"name": "bug"}]},
            {**issue(18092, "Bare issue"), "labels": []},
            # Workflow-labeled issues -> MUST NOT be flagged as unlabeled!
            {**issue(201, "Tracking"), "labels": [{"name": "tracking"}]},
            {**issue(202, "Blocked"), "labels": [{"name": "blocked"}]},
            {**issue(203, "Triage"), "labels": [{"name": "needs-triage"}]},
            {**issue(204, "Human"), "labels": [{"name": "ready-for-human"}]},
        ]
        self.github({
            "mingster/dotfiles": {
                "issue open": opened,
                "pr open": [
                    {"number": 700, "title": "active pr", "url": "https://example.test/pull/700",
                     "headRefName": "dev/700", "mergeable": "MERGEABLE", "createdAt": ago(0.2), "isDraft": False,
                     "body": "", "files": [{"path": "src/pr_file.py"}]},
                ],
            },
        })
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("Ready work: 2 open ready-for-agent issues, which is under the floor.", cap)
        self.assertIn("Unlabeled open issues: 2.", cap)
        self.assertIn("`unlabeled_issues`", cap)
        self.assertIn("#18079", cap)
        self.assertIn("#18092", cap)
        for safe in ("#201", "#202", "#203", "#204"):
            self.assertNotIn(safe, cap)

    def test_pr_close_time_metrics_degrade_when_gh_fails(self):
        self.github({"fail": ["mingster/dotfiles", "example-org/app"]})
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("PR time-to-close (24h): unknown, gh could not be read.", cap)
        self.assertIn("Open PRs > 60m: unknown, open PRs could not be read.", cap)


if __name__ == "__main__":
    unittest.main()
