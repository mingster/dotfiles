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
import json, os, re, sys, time
args = sys.argv[1:]
data = json.load(open(os.environ["FAKE_GH_DATA"]))
log_path = os.environ.get("FAKE_GH_LOG")
if log_path:
    with open(log_path, "a") as fh:
        fh.write(" ".join(args) + "\\n")
if args and args[0] == "api":
    sleep_s = float(data.get("sleep_api", 0) or 0)
    if sleep_s > 0:
        time.sleep(sleep_s)
    endpoint = args[1] if len(args) > 1 else ""
    m = re.match(r"^repos/([^/]+/[^/]+)/issues/(\\d+)/comments", endpoint)
    if not m:
        sys.exit(f"unexpected api endpoint: {{endpoint}}")
    repo, num = m.group(1), m.group(2)
    fail_api = set(data.get("fail_api", []))
    if "*" in fail_api or repo in fail_api or f"{{repo}}#{{num}}" in fail_api:
        sys.exit("HTTP 502: Bad Gateway")
    print(json.dumps(data.get("comments", {{}}).get(f"{{repo}}#{{num}}", [])))
    sys.exit(0)
repo = args[args.index("--repo") + 1]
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
                  "labels": [{"name": "ready-for-agent"}]} for n in range(12)]
        self.github({"mingster/dotfiles": {"issue open": ready}})
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("fill every free fleet slot", cap)
        self.assertIn('`target_workers: "auto"`, `max_workers: "auto"`', cap)
        self.assertNotRegex(cap, r"\d+ to \d+ (?:concurrent workers|builders)")
        self.assertIn("Ready work: 12 open ready-for-agent issues, which meets the floor.", cap)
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
        self.assertIn("0 open ready-for-agent issues, floor 12", cap)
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
        self.assertIn("PR stage latency (24h): unknown, gh could not be read.", cap)
        self.assertIn("Open PRs awaiting close (>10m): unknown, open PRs could not be read.", cap)

    def test_worker_startup_latency_metrics_and_slow_bottleneck(self):
        log_path = self.home / ".local/state/worker-startup/durations.log"
        log_path.parent.mkdir(parents=True, exist_ok=True)
        lines = [
            f"{ago(30)} worker-startup run=old duration_s=400",
            "malformed line with no timestamp",
            f"{ago(5)} worker-startup run=bad duration_s=notanumber",
            f"{ago(4)} worker-startup run=r1 duration_s=20",
            f"{ago(3)} worker-startup run=r2 duration_s=30",
            f"{ago(2)} worker-startup run=r3 duration_s=40",
            f"{ago(1)} worker-startup run=r4 duration_s=100",
            f"{ago(0.5)} worker-startup run=r5 duration_s=150",
        ]
        log_path.write_text("\n".join(lines) + "\n")
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("Worker startup (24h): median 40s, P90 150s, >=90s: 2/5.", cap)
        self.assertIn("`worker_startup_slow`", cap)
        self.assertIn("durations.log", cap)
        self.assertIn("Fleet bottlenecks: 2.", self.call.read_text())  # backlog_floor + worker_startup_slow

        # Below n=5 sample threshold: reports metrics, does not fire worker_startup_slow bottleneck.
        alt_log = self.home / "alt-durations.log"
        alt_log.write_text("\n".join([
            f"{ago(2)} worker-startup run=r1 duration_s=120",
            f"{ago(1)} worker-startup run=r2 duration_s=140",
            f"{ago(0.5)} worker-startup run=r3 duration_s=150",
            f"{ago(0.2)} worker-startup run=r4 duration_s=160",
        ]) + "\n")
        cap_small = self.section(
            self.brief(CLEAN, WORKER_STARTUP_DURATIONS_LOG=str(alt_log)),
            "Fleet capacity and bottlenecks",
        )
        self.assertIn("Worker startup (24h): median 145s, P90 160s, >=90s: 4/4.", cap_small)
        self.assertNotIn("`worker_startup_slow`", cap_small)

        # Fast launches (P90 < 90s): no worker_startup_slow bottleneck.
        alt_log.write_text("\n".join(
            f"{ago(0.1 * (i + 1))} worker-startup run=f{i} duration_s={20 + i * 5}" for i in range(6)
        ) + "\n")
        cap_fast = self.section(
            self.brief(CLEAN, WORKER_STARTUP_DURATIONS_LOG=str(alt_log)),
            "Fleet capacity and bottlenecks",
        )
        self.assertIn("Worker startup (24h): median 32s, P90 45s, >=90s: 0/6.", cap_fast)
        self.assertNotIn("`worker_startup_slow`", cap_fast)

    def test_worker_startup_negative_paths_missing_empty_malformed_unreadable(self):
        # Missing default durations.log
        cap_missing = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("Worker startup (24h): unknown, durations.log not found.", cap_missing)
        self.assertNotIn("`worker_startup_slow`", cap_missing)

        # Empty log
        empty_log = self.home / "empty-durations.log"
        empty_log.write_text("")
        cap_empty = self.section(
            self.brief(CLEAN, WORKER_STARTUP_DURATIONS_LOG=str(empty_log)),
            "Fleet capacity and bottlenecks",
        )
        self.assertIn("Worker startup (24h): no entries in the last 24 hours.", cap_empty)

        # Only stale and malformed entries
        empty_log.write_text(f"{ago(48)} worker-startup run=old duration_s=120\nnot-a-timestamp duration_s=99\n")
        cap_stale = self.section(
            self.brief(CLEAN, WORKER_STARTUP_DURATIONS_LOG=str(empty_log)),
            "Fleet capacity and bottlenecks",
        )
        self.assertIn("Worker startup (24h): no entries in the last 24 hours.", cap_stale)

        # Unreadable path (a directory instead of a file)
        unreadable = self.home / "dir-as-log"
        unreadable.mkdir()
        text_unreadable = self.brief(CLEAN, WORKER_STARTUP_DURATIONS_LOG=str(unreadable))
        self.assertIn("Worker startup (24h): unknown, could not read durations.log",
                      self.section(text_unreadable, "Fleet capacity and bottlenecks"))
        self.assertIn("worker-startup: could not read durations.log", self.section(text_unreadable, "Degraded mode"))

    def test_pr_stage_latency_merge_tail_bounces_and_bottleneck(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.github({
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 701, "title": "feat: a", "url": "https://example.test/pull/701",
                     "createdAt": mins_ago(100), "mergedAt": mins_ago(60), "closingIssuesReferences": []},
                    {"number": 702, "title": "feat: b", "url": "https://example.test/pull/702",
                     "createdAt": mins_ago(90), "mergedAt": mins_ago(45), "closingIssuesReferences": []},
                    {"number": 703, "title": "feat: c", "url": "https://example.test/pull/703",
                     "createdAt": mins_ago(80), "mergedAt": mins_ago(38), "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#701": [
                    {"created_at": mins_ago(90), "body": "Review: PASS head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa model=opus"},
                    {"created_at": mins_ago(88), "body": "Checks: FAIL head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\nlint failed"},
                    {"created_at": mins_ago(80), "body": "Checks: PASS head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
                    {"created_at": mins_ago(70), "body": "Verdict: PASS head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa verifier=v1 author=b1"},
                ],
                "mingster/dotfiles#702": [
                    {"created_at": mins_ago(80), "body": "Review: PASS head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb model=opus"},
                    {"created_at": mins_ago(70), "body": "Checks: PASS head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
                    {"created_at": mins_ago(60), "body": "Verdict: PASS+NOTES head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb verifier=v2 author=b2"},
                    {"created_at": mins_ago(55), "body": "post-verdict: SHIP REFUSED: branch behind main"},
                ],
                "mingster/dotfiles#703": [
                    {"created_at": mins_ago(60), "body": "Review: PASS head=cccccccccccccccccccccccccccccccccccccccc model=opus"},
                    {"created_at": mins_ago(50), "body": "Checks: PASS head=cccccccccccccccccccccccccccccccccccccccc"},
                    {"created_at": mins_ago(40), "body": "Verdict: PASS head=cccccccccccccccccccccccccccccccccccccccc verifier=v3 author=b3"},
                ],
            },
        })
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn(
            "PR stage latency (24h, n=3): Open->Review 10m, Open->Checks 20m, Open->Verdict 30m, "
            "LastGate->Merge median 10m / P90 15m (n=3).",
            cap,
        )
        self.assertIn("PR bounces (24h): Checks: FAIL 1/3 PRs, PASS+NOTES 1/3 Verdict PRs.", cap)
        self.assertIn("`pr_merge_tail_slow`", cap)
        self.assertIn("LastGate->Merge median 10m, P90 15m (n=3)", cap)
        self.assertIn("PASS+NOTES bounces on 1/3 Verdict PRs (33%)", cap)
        self.assertNotIn("SHIP REFUSED", cap)

        # Bounce-only trigger: fast merge tail (2m) but >=30% Verdict bounces still surfaces pr_merge_tail_slow.
        self.github({
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 711, "title": "feat: fast1", "url": "https://example.test/pull/711",
                     "createdAt": mins_ago(40), "mergedAt": mins_ago(18), "closingIssuesReferences": []},
                    {"number": 712, "title": "feat: fast2", "url": "https://example.test/pull/712",
                     "createdAt": mins_ago(30), "mergedAt": mins_ago(8), "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#711": [
                    {"created_at": mins_ago(20), "body": "Verdict: PASS+NOTES head=dddddddddddddddddddddddddddddddddddddddd verifier=v1 author=b1"},
                ],
                "mingster/dotfiles#712": [
                    {"created_at": mins_ago(10), "body": "Verdict: PASS head=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee verifier=v2 author=b2"},
                ],
            },
        })
        cap_bounce = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("`pr_merge_tail_slow`", cap_bounce)
        self.assertIn("PASS+NOTES bounces on 1/2 Verdict PRs (50%)", cap_bounce)
        self.assertNotIn("SHIP REFUSED", cap_bounce)

        # Clean fast merge tail (2m) with 0 bounces: does not surface pr_merge_tail_slow.
        self.github({
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 721, "title": "feat: clean1", "url": "https://example.test/pull/721",
                     "createdAt": mins_ago(40), "mergedAt": mins_ago(18), "closingIssuesReferences": []},
                    {"number": 722, "title": "feat: clean2", "url": "https://example.test/pull/722",
                     "createdAt": mins_ago(35), "mergedAt": mins_ago(13), "closingIssuesReferences": []},
                    {"number": 723, "title": "feat: clean3", "url": "https://example.test/pull/723",
                     "createdAt": mins_ago(30), "mergedAt": mins_ago(8), "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#721": [{"created_at": mins_ago(20), "body": "Verdict: PASS head=1111111111111111111111111111111111111111 verifier=v1 author=b1"}],
                "mingster/dotfiles#722": [{"created_at": mins_ago(15), "body": "Verdict: PASS head=2222222222222222222222222222222222222222 verifier=v1 author=b1"}],
                "mingster/dotfiles#723": [{"created_at": mins_ago(10), "body": "Verdict: PASS head=3333333333333333333333333333333333333333 verifier=v1 author=b1"}],
            },
        })
        cap_clean = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("LastGate->Merge median 2m / P90 2m (n=3).", cap_clean)
        self.assertNotIn("`pr_merge_tail_slow`", cap_clean)

    def test_open_prs_awaiting_close_and_bottleneck(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.github({
            "mingster/dotfiles": {
                "pr open": [
                    {"number": 910, "title": "ready review and checks", "url": "https://example.test/pull/910",
                     "headRefName": "dev/910", "headRefOid": "aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111",
                     "mergeable": "MERGEABLE", "createdAt": mins_ago(45), "isDraft": False},
                    {"number": 911, "title": "ready with verdict", "url": "https://example.test/pull/911",
                     "headRefName": "dev/911", "headRefOid": "bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222",
                     "mergeable": "MERGEABLE", "createdAt": mins_ago(50), "isDraft": False},
                    {"number": 912, "title": "recent verdict 5m ago", "url": "https://example.test/pull/912",
                     "headRefName": "dev/912", "headRefOid": "cccc3333cccc3333cccc3333cccc3333cccc3333",
                     "mergeable": "MERGEABLE", "createdAt": mins_ago(45), "isDraft": False},
                    {"number": 913, "title": "stale head pass only", "url": "https://example.test/pull/913",
                     "headRefName": "dev/913", "headRefOid": "dddd4444dddd4444dddd4444dddd4444dddd4444",
                     "mergeable": "MERGEABLE", "createdAt": mins_ago(45), "isDraft": False},
                    {"number": 914, "title": "failing checks", "url": "https://example.test/pull/914",
                     "headRefName": "dev/914", "headRefOid": "eeee5555eeee5555eeee5555eeee5555eeee5555",
                     "mergeable": "MERGEABLE", "createdAt": mins_ago(45), "isDraft": False},
                    {"number": 915, "title": "draft pr", "url": "https://example.test/pull/915",
                     "headRefName": "dev/915", "headRefOid": "ffff6666ffff6666ffff6666ffff6666ffff6666",
                     "mergeable": "MERGEABLE", "createdAt": mins_ago(45), "isDraft": True},
                ],
            },
            "comments": {
                "mingster/dotfiles#910": [
                    {"created_at": mins_ago(30), "body": "Review: PASS head=aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111 model=opus"},
                    {"created_at": mins_ago(25), "body": "Checks: PASS head=aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111"},
                ],
                "mingster/dotfiles#911": [
                    {"created_at": mins_ago(40), "body": "Review: PASS head=bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222 model=opus"},
                    {"created_at": mins_ago(35), "body": "Checks: PASS head=bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222"},
                    {"created_at": mins_ago(15), "body": "Verdict: PASS head=bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222 verifier=v1 author=b1"},
                ],
                "mingster/dotfiles#912": [
                    {"created_at": mins_ago(40), "body": "Review: PASS head=cccc3333cccc3333cccc3333cccc3333cccc3333 model=opus"},
                    {"created_at": mins_ago(35), "body": "Checks: PASS head=cccc3333cccc3333cccc3333cccc3333cccc3333"},
                    {"created_at": mins_ago(5), "body": "Verdict: PASS head=cccc3333cccc3333cccc3333cccc3333cccc3333 verifier=v1 author=b1"},
                ],
                "mingster/dotfiles#913": [
                    {"created_at": mins_ago(30), "body": "Review: PASS head=0000000000000000000000000000000000000000 model=opus"},
                    {"created_at": mins_ago(25), "body": "Checks: PASS head=0000000000000000000000000000000000000000"},
                ],
                "mingster/dotfiles#914": [
                    {"created_at": mins_ago(30), "body": "Review: PASS head=eeee5555eeee5555eeee5555eeee5555eeee5555 model=opus"},
                    {"created_at": mins_ago(25), "body": "Checks: FAIL head=eeee5555eeee5555eeee5555eeee5555eeee5555"},
                ],
                "mingster/dotfiles#915": [
                    {"created_at": mins_ago(30), "body": "Review: PASS head=ffff6666ffff6666ffff6666ffff6666ffff6666 model=opus"},
                    {"created_at": mins_ago(25), "body": "Checks: PASS head=ffff6666ffff6666ffff6666ffff6666ffff6666"},
                ],
            },
        })
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("Open PRs awaiting close (>10m): 2.", cap)
        self.assertIn("[mingster/dotfiles#910](https://example.test/pull/910) ready review and checks (25m since last gate)", cap)
        self.assertIn("[mingster/dotfiles#911](https://example.test/pull/911) ready with verdict (15m since last gate)", cap)
        for skipped in ("#912", "#913", "#914", "#915"):
            self.assertNotIn(skipped, cap)
        self.assertIn("`prs_awaiting_close`", cap)
        self.assertIn("2 open PR(s) passed gates and idle >10m", cap)

    def test_stage_sample_limit_and_budget_exhaustion_negative_paths(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        # Zero merged PRs degrades cleanly with explicit message.
        cap_zero = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("PR stage latency (24h): no merged PRs in the last 24 hours.", cap_zero)
        self.assertIn("Open PRs awaiting close (>10m): 0.", cap_zero)

        # 25 merged PRs in one repo -> bounded to STAGE_SAMPLE_LIMIT = 20 REST reads, no GraphQL.
        gh_log = self.home / "gh.log"
        merged_25 = [
            {"number": 800 + i, "title": f"feat: pr {i}", "url": f"https://example.test/pull/{800 + i}",
             "createdAt": mins_ago(60 + i), "mergedAt": mins_ago(10 + i), "closingIssuesReferences": []}
            for i in range(25)
        ]
        self.github({
            "mingster/dotfiles": {"pr merged": merged_25},
            "comments": {
                f"mingster/dotfiles#{800 + i}": [
                    {"created_at": mins_ago(12 + i), "body": "Review: PASS head=1111111111111111111111111111111111111111 model=opus"}
                ]
                for i in range(25)
            },
        })
        cap_25 = self.section(self.brief(CLEAN, FAKE_GH_LOG=str(gh_log)), "Fleet capacity and bottlenecks")
        self.assertIn("PR stage latency (24h, n=20):", cap_25)
        api_calls = [line for line in gh_log.read_text().splitlines() if line.startswith("api ")]
        self.assertEqual(len(api_calls), 20)
        self.assertFalse(any("graphql" in line for line in gh_log.read_text().splitlines()))

        # Budget exhaustion during comment reads degrades cleanly with explicit partial/unknown notes.
        self.github({
            "sleep_api": 0.25,
            "mingster/dotfiles": {
                "pr merged": merged_25[:4],
                "pr open": [
                    {"number": 950, "title": "open a", "url": "https://example.test/pull/950",
                     "headRefName": "dev/950", "mergeable": "MERGEABLE", "createdAt": mins_ago(40), "isDraft": False},
                ],
            },
            "comments": {
                "mingster/dotfiles#800": [
                    {"created_at": mins_ago(12), "body": "Review: PASS head=1111111111111111111111111111111111111111 model=opus"}
                ],
            },
        })
        text_budget = self.brief(CLEAN, SELF_REGRESSION_GH_BUDGET="0.4")
        cap_budget = self.section(text_budget, "Fleet capacity and bottlenecks")
        self.assertIn("limit for gh was used up", self.section(text_budget, "Degraded mode"))
        self.assertRegex(cap_budget, r"PR stage latency \(24h.*(?:partial: \d+ unread|unknown, PR comments could not be read)")
        self.assertIn("Open PRs awaiting close (>10m): unknown, PR comments could not be read", cap_budget)

        # Total gh api error on comments -> unknown + degraded mode, never false clean.
        self.github({
            "fail_api": ["*"],
            "mingster/dotfiles": {
                "pr merged": merged_25[:2],
                "pr open": [
                    {"number": 951, "title": "open b", "url": "https://example.test/pull/951",
                     "headRefName": "dev/951", "mergeable": "MERGEABLE", "createdAt": mins_ago(40), "isDraft": False},
                ],
            },
        })
        text_err = self.brief(CLEAN)
        cap_err = self.section(text_err, "Fleet capacity and bottlenecks")
        self.assertIn("PR stage latency (24h): unknown, PR comments could not be read (HTTP 502: Bad Gateway).", cap_err)
        self.assertIn("Open PRs awaiting close (>10m): unknown, PR comments could not be read (1 open PRs unread).", cap_err)
        self.assertIn("PR comments were not read for 3 PR(s)", self.section(text_err, "Degraded mode"))

    def test_waived_role_receipts_suppressed_while_owner_only_paths_still_fire(self):
        lines = [
            f"FINDING receipt: /repo: abc{i:02d} touches templates/agent-team/.claude/agents without an Owner-approved: trailer (docs: update role {i})"
            for i in range(25)
        ] + [
            "FINDING receipt: /repo: def01 touches .claude/agents/dev.md without an Owner-approved: trailer (edit)",
            "FINDING receipt: /repo: def02 touches docs/agents/team.md without an Owner-approved: trailer (docs)",
            "FINDING receipt: /repo: bad01 touches .claude/hooks/guard-bash.py without an Owner-approved: trailer (hook edit)",
            "FINDING receipt: /repo: bad02 touches .claude/settings.json without an Owner-approved: trailer (settings edit)",
            "FINDING receipt: /repo: bad03 touches bin/owner-approve.sh without an Owner-approved: trailer (approve edit)",
            "FINDING receipt: /repo: bad04 touches script/lib/protected-paths.sh without an Owner-approved: trailer (protected edit)",
            "FINDING receipt: /repo: bad05 touches .claude/agents/dev.md and .claude/settings.json without an Owner-approved: trailer (mixed)",
            "team-audit: 32 finding(s)",
            "## Auto-file summary (x, repo=o/r, dry_run=no)",
        ]
        text = self.brief("\n".join(lines) + "\n")
        found = self.section(text, "Findings today")
        self.assertTrue(found.startswith("Findings today: 5 findings\n"), found)
        self.assertIn("Waived per 2026-11-28 owner rule (role/agent-guide files): 27.", found)
        for waived in ("abc00", "abc24", "def01", "def02"):
            self.assertNotIn(waived, found)
        for real in ("bad01", "bad02", "bad03", "bad04", "bad05"):
            self.assertIn(real, found)

    def test_four_p0_bottleneck_detectors_positive_and_negative(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        sha_dup = "a" * 40
        sha_other = "b" * 40
        self.github({
            "mingster/dotfiles": {
                "issue open": [
                    # Starving P0 (#100): 2 open dependents (#102, #103), waiting 45m behind claimed P2 (#101) with 0 dependents
                    {"number": 100, "title": "P0 unblocker", "url": "https://example.test/i/100",
                     "createdAt": mins_ago(50), "labels": [{"name": "P0"}, {"name": "ready-for-agent"}],
                     "body": "## Allowed files\n- script/core.py\n- changelog.d/\n"},
                    {"number": 101, "title": "P2 leaf", "url": "https://example.test/i/101",
                     "createdAt": mins_ago(35), "labels": [{"name": "P2"}, {"name": "status:\u9032\u884c\u4e2d"}],
                     "body": "## Allowed files\n- script/core.py\n"},
                    {"number": 102, "title": "Dependent 1", "url": "https://example.test/i/102",
                     "createdAt": mins_ago(40), "labels": [{"name": "P1"}], "body": "Blocked by: #100\n"},
                    {"number": 103, "title": "Dependent 2", "url": "https://example.test/i/103",
                     "createdAt": mins_ago(30), "labels": [{"name": "P2"}], "body": "Blocked by: #100\n"},
                    # Non-starving P0 (#110): shares only changelog.d/ with claimed #111
                    {"number": 110, "title": "P0 changelog only", "url": "https://example.test/i/110",
                     "createdAt": mins_ago(50), "labels": [{"name": "P0"}, {"name": "ready-for-agent"}],
                     "body": "## Allowed files\n- script/other.py\n- changelog.d/\n"},
                    {"number": 111, "title": "P2 changelog only", "url": "https://example.test/i/111",
                     "createdAt": mins_ago(40), "labels": [{"name": "P2"}, {"name": "status:\u9032\u884c\u4e2d"}],
                     "body": "## Allowed files\n- script/unrelated.py\n- changelog.d/\n"},
                    {"number": 112, "title": "Dep on 110", "url": "https://example.test/i/112",
                     "createdAt": mins_ago(40), "labels": [{"name": "P2"}], "body": "Blocked by: #110\n"},
                    # Non-starving P0 (#120): runner only 10m old (<=20m wait)
                    {"number": 120, "title": "P0 fresh wait", "url": "https://example.test/i/120",
                     "createdAt": mins_ago(50), "labels": [{"name": "P0"}, {"name": "ready-for-agent"}],
                     "body": "## Allowed files\n- script/fresh.py\n"},
                    {"number": 121, "title": "P2 fresh runner", "url": "https://example.test/i/121",
                     "createdAt": mins_ago(10), "labels": [{"name": "P2"}, {"name": "status:\u9032\u884c\u4e2d"}],
                     "body": "## Allowed files\n- script/fresh.py\n"},
                    {"number": 122, "title": "Dep on 120", "url": "https://example.test/i/122",
                     "createdAt": mins_ago(40), "labels": [{"name": "P2"}], "body": "Blocked by: #120\n"},
                ],
                "pr merged": [
                    # P0 slow (>30m) + 3x duplicate Checks: PASS on same SHA
                    {"number": 201, "title": "fix(p0): slow", "url": "https://example.test/pull/201",
                     "createdAt": mins_ago(90), "mergedAt": mins_ago(45), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                    # P0 fast (20m) but 2 Review: FAIL rework rounds (>1)
                    {"number": 202, "title": "fix(p0): rework", "url": "https://example.test/pull/202",
                     "createdAt": mins_ago(60), "mergedAt": mins_ago(40), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                    # P0 fast (15m) and 1 Review: FAIL -> clean
                    {"number": 203, "title": "fix(p0): clean", "url": "https://example.test/pull/203",
                     "createdAt": mins_ago(50), "mergedAt": mins_ago(35), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                    # P2 slow (120m) with allowed-files test bounce & mechanical redesign kill
                    {"number": 204, "title": "feat(p2): bounced", "url": "https://example.test/pull/204",
                     "createdAt": mins_ago(160), "mergedAt": mins_ago(40), "labels": [{"name": "P2"}],
                     "closingIssuesReferences": []},
                    # Clean passing PR mentioning Allowed files and tests + different SHA Checks: PASS
                    {"number": 205, "title": "feat(p2): clean", "url": "https://example.test/pull/205",
                     "createdAt": mins_ago(80), "mergedAt": mins_ago(40), "labels": [{"name": "P2"}],
                     "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#201": [
                    {"created_at": mins_ago(80), "body": f"Checks: PASS head={sha_dup}"},
                    {"created_at": mins_ago(75), "body": f"Checks: PASS head={sha_dup}"},
                    {"created_at": mins_ago(70), "body": f"Checks: PASS head={sha_dup}"},
                ],
                "mingster/dotfiles#202": [
                    {"created_at": mins_ago(55), "body": f"Review: FAIL head={sha_dup} model=opus\nFix edge case"},
                    {"created_at": mins_ago(50), "body": f"Review: FAIL head={sha_other} model=opus\nFix second case"},
                ],
                "mingster/dotfiles#203": [
                    {"created_at": mins_ago(45), "body": f"Review: FAIL head={sha_dup} model=gemini-4-neon-high\nClass: design agent=antigravity\nAllowed files are fine. Fix the tests."},
                    {"created_at": mins_ago(40), "body": f"Review: PASS head={sha_other} model=opus"},
                ],
                "mingster/dotfiles#204": [
                    {"created_at": mins_ago(100), "body": f"Review: FAIL head={sha_dup} model=opus\nTouched script/tests/foo.test.ts outside Allowed files"},
                    {"created_at": mins_ago(80), "body": f"Verdict: FAIL head={sha_other}\nRedesign due: mechanical fix broke seed assumptions"},
                ],
                "mingster/dotfiles#205": [
                    {"created_at": mins_ago(70), "body": f"Checks: PASS head={sha_dup} runner=linux"},
                    {"created_at": mins_ago(68), "body": f"Checks: PASS head={sha_dup} runner=mac"},
                    {"created_at": mins_ago(65), "body": f"Checks: PASS head={sha_other}"},
                    {"created_at": mins_ago(60), "body": f"Review: PASS head={sha_other} model=opus\nAll Allowed files and tests look good"},
                ],
            },
        })
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn(
            "P0 bottleneck detectors (24h): p0_cycle_time=2, allowed_files_test_bounces=1, "
            "mechanical_redesign_kills=1, duplicate_head_checks_per_sha=1, p0_overlap_downstream_starvation=1.",
            cap,
        )
        for name in (
            "`p0_cycle_time`",
            "`allowed_files_test_bounces`",
            "`mechanical_redesign_kills`",
            "`duplicate_head_checks_per_sha`",
            "`p0_overlap_downstream_starvation`",
        ):
            self.assertIn(name, cap)
        self.assertIn("pull/201", cap)
        self.assertIn("pull/202", cap)
        self.assertNotIn("pull/203", cap)
        self.assertIn("pull/204", cap)
        self.assertNotIn("pull/205", cap)
        self.assertIn("#100", cap)
        self.assertNotIn("#110", cap)
        self.assertNotIn("#120", cap)

    def _run_bottleneck_check(self, now_dt, state_path, audit="", cooldown=120, **env):
        if self.call.exists():
            self.call.unlink()
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT), "--bottleneck-check",
                "--state-file", str(state_path),
                "--cooldown-minutes", str(cooldown),
                "--now", now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
            ],
            input=audit,
            capture_output=True,
            text=True,
            env={**self.env, **env},
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout.strip()

    def test_bottleneck_check_clean_emits_zero_escalations(self):
        state_path = self.home / "alerts.json"
        waived_only = (
            "FINDING receipt: /repo: abc01 touches .claude/agents/dev.md without an Owner-approved: trailer (edit)\n"
        )
        out = self._run_bottleneck_check(NOW, state_path, audit=waived_only)
        self.assertEqual(out, "bottlenecks=0 escalation=none")
        self.assertFalse(self.call.exists())
        self.assertFalse(state_path.exists())

    def test_bottleneck_check_top3_cap_and_cooldown_dedup(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        sha = "c" * 40
        self.github({
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 301, "title": "p0 a", "url": "https://example.test/pull/301",
                     "createdAt": mins_ago(90), "mergedAt": mins_ago(40), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                    {"number": 302, "title": "p0 b", "url": "https://example.test/pull/302",
                     "createdAt": mins_ago(80), "mergedAt": mins_ago(35), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                    {"number": 303, "title": "dup c", "url": "https://example.test/pull/303",
                     "createdAt": mins_ago(40), "mergedAt": mins_ago(20), "labels": [{"name": "P2"}],
                     "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#303": [
                    {"created_at": mins_ago(30), "body": f"Checks: PASS head={sha}"},
                    {"created_at": mins_ago(28), "body": f"Checks: PASS head={sha}"},
                ],
            },
        })
        real_hook_receipt = (
            "FINDING receipt: /repo: dead01 touches .claude/hooks/guard-bash.py without an Owner-approved: trailer (hook)\n"
        )
        state_path = self.home / "alerts.json"
        out1 = self._run_bottleneck_check(NOW, state_path, audit=real_hook_receipt)
        self.assertEqual(out1, "bottlenecks=4 new=4 escalation=sent")
        call = json.loads(self.call.read_text())
        option = dict(zip(call[2::2], call[3::2]))
        self.assertEqual((option["--to"], option["--run"], option["--type"]), ("run:run_1", "run_1", "status"))
        self.assertEqual(option["--subject"], "Self-regression P0 bottlenecks")
        body_lines = option["--body"].splitlines()
        self.assertLessEqual(len(body_lines), 15, option["--body"])
        self.assertIn("Top-3 Real Bottlenecks (4 active, 4 new)", option["--body"])
        self.assertIn("receipt (P1)", option["--body"])
        self.assertIn("mingster/dotfiles#301", option["--body"])
        self.assertIn("mingster/dotfiles#302", option["--body"])
        # 4th item (#303) was deferred out of Top-3, so it is NOT stamped into cooldown state yet.
        saved = json.loads(state_path.read_text())["alerts"]
        self.assertEqual(len(saved), 3)
        self.assertFalse(any("303" in fp for fp in saved))

        # Second run with only the 3 already-alerted bottlenecks within cooldown -> deduplicated, 0 sends.
        self.github({
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 301, "title": "p0 a", "url": "https://example.test/pull/301",
                     "createdAt": mins_ago(90), "mergedAt": mins_ago(40), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                    {"number": 302, "title": "p0 b", "url": "https://example.test/pull/302",
                     "createdAt": mins_ago(80), "mergedAt": mins_ago(35), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                ],
            },
        })
        out2 = self._run_bottleneck_check(NOW + dt.timedelta(minutes=30), state_path, audit=real_hook_receipt)
        self.assertEqual(out2, "bottlenecks=3 escalation=deduped")
        self.assertFalse(self.call.exists())

        # After cooldown expires (>120m), alert fires again.
        out3 = self._run_bottleneck_check(NOW + dt.timedelta(minutes=125), state_path, audit=real_hook_receipt)
        self.assertEqual(out3, "bottlenecks=3 new=3 escalation=sent")
        self.assertTrue(self.call.exists())

    def test_bottleneck_check_failed_send_does_not_record_cooldown(self):
        state_path = self.home / "alerts.json"
        real_hook_receipt = (
            "FINDING receipt: /repo: dead02 touches .claude/settings.json without an Owner-approved: trailer (settings)\n"
        )
        out = self._run_bottleneck_check(NOW, state_path, audit=real_hook_receipt, FAKE_ORCA_FAIL="1")
        self.assertEqual(out, "bottlenecks=1 new=1 escalation=failed")
        self.assertFalse(state_path.exists())

    def test_precheck_bottleneck_mode_skips_full_audit(self):
        tree = self.home / "dotfiles-bc"
        (tree / "script").mkdir(parents=True)
        # If precheck mistakenly called team-audit.sh, it would exit 99.
        self.executable(tree / "script/team-audit.sh", "#!/usr/bin/env bash\nexit 99\n")
        (tree / "script/self-regression-daily-brief.py").symlink_to(SCRIPT)
        summary, log = self.home / "bc-summary.txt", self.home / "bc.log"
        proc = subprocess.run(
            ["bash", str(PRECHECK), "--bottleneck-check"],
            capture_output=True,
            text=True,
            timeout=60,
            env={
                **self.env,
                "DOTFILES": str(tree),
                "TEAM_AUDIT_DAILY_LOG": str(log),
                "AUTOMATION_TRACE_SUMMARY_FILE": str(summary),
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(summary.read_text().strip(), "bottlenecks=0 escalation=none")
        self.assertIn("team-audit-bottleneck bottlenecks=0 escalation=none", log.read_text())

    def test_needs_redesign_triggers_mechanical_redesign_kills(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        sha = "d" * 40
        self.github({
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 401, "title": "fix: redesign kill", "url": "https://example.test/pull/401",
                     "createdAt": mins_ago(60), "mergedAt": mins_ago(30), "labels": [{"name": "P2"}],
                     "closingIssuesReferences": []},
                    {"number": 402, "title": "fix: normal design class fail", "url": "https://example.test/pull/402",
                     "createdAt": mins_ago(60), "mergedAt": mins_ago(30), "labels": [{"name": "P2"}],
                     "closingIssuesReferences": []},
                    {"number": 403, "title": "fix: second mechanical fail warning", "url": "https://example.test/pull/403",
                     "createdAt": mins_ago(60), "mergedAt": mins_ago(30), "labels": [{"name": "P2"}],
                     "closingIssuesReferences": []},
                    {"number": 404, "title": "fix: redesign due line start", "url": "https://example.test/pull/404",
                     "createdAt": mins_ago(60), "mergedAt": mins_ago(30), "labels": [{"name": "P2"}],
                     "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#401": [
                    {"created_at": mins_ago(45), "body": f"Review: FAIL head={sha} model=gemini-4-neon-high\nClass: design agent=antigravity\nEscalated to needs-redesign after repeated failures"},
                ],
                "mingster/dotfiles#402": [
                    {"created_at": mins_ago(45), "body": f"Review: FAIL head={sha} model=gemini-4-neon-high\nClass: design agent=antigravity\nAllowed files are fine. Fix tests in script/foo.py. Avoid needs-redesign prose."},
                ],
                "mingster/dotfiles#403": [
                    {"created_at": mins_ago(45), "body": f"Review: FAIL head={sha} model=opus\nClass: mechanical\nThird patch allowed: one more fix on this PR. The next FAIL is Redesign due."},
                ],
                "mingster/dotfiles#404": [
                    {"created_at": mins_ago(45), "body": f"Review: FAIL head={sha} model=opus\nRedesign due: second non-mechanical FAIL. No further patch on this PR."},
                ],
            },
        })
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("mechanical_redesign_kills=2", cap)
        self.assertIn("allowed_files_test_bounces=0", cap)
        self.assertIn("pull/401", cap)
        self.assertIn("pull/404", cap)
        self.assertNotIn("pull/402", cap)
        self.assertNotIn("pull/403", cap)

    def test_starvation_ignores_cross_repo_overlap_and_hold_labels(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.configure({
            "runs": [{"id": "run_1", "terminal": "term_1"}],
            "pr_watch": {"repos": ["example-org/repo-a", "example-org/repo-b"]},
        })
        self.github({
            "example-org/repo-a": {
                "issue open": [
                    # Ready P0 in repo-a with 1 dependent and common relative paths
                    {"number": 10, "title": "P0 in repo A", "url": "https://example.test/a/i/10",
                     "createdAt": mins_ago(50), "labels": [{"name": "P0"}, {"name": "ready-for-agent"}],
                     "body": "## Allowed files\n- README.md\n- package.json\n- script/\n"},
                    {"number": 11, "title": "Dep in repo A", "url": "https://example.test/a/i/11",
                     "createdAt": mins_ago(45), "labels": [{"name": "P1"}], "body": "Blocked by: #10\n"},
                    # Hold-labeled P0s in repo-a sharing hold/blocked.py with claimed leaf in repo-a
                    {"number": 20, "title": "Blocked P0", "url": "https://example.test/a/i/20",
                     "createdAt": mins_ago(50), "labels": [{"name": "P0"}, {"name": "ready-for-agent"}, {"name": "blocked"}],
                     "body": "## Allowed files\n- hold/blocked.py\n"},
                    {"number": 21, "title": "Dep on 20", "url": "https://example.test/a/i/21",
                     "createdAt": mins_ago(45), "labels": [{"name": "P1"}], "body": "Blocked by: #20\n"},
                    {"number": 22, "title": "Owner P0", "url": "https://example.test/a/i/22",
                     "createdAt": mins_ago(50), "labels": [{"name": "P0"}, {"name": "owner"}],
                     "body": "## Allowed files\n- hold/blocked.py\n"},
                    {"number": 23, "title": "Dep on 22", "url": "https://example.test/a/i/23",
                     "createdAt": mins_ago(45), "labels": [{"name": "P1"}], "body": "Blocked by: #22\n"},
                    {"number": 24, "title": "Triage P0", "url": "https://example.test/a/i/24",
                     "createdAt": mins_ago(50), "labels": [{"name": "P0"}, {"name": "ready-for-agent"}, {"name": "needs-triage"}],
                     "body": "## Allowed files\n- hold/blocked.py\n"},
                    {"number": 25, "title": "Dep on 24", "url": "https://example.test/a/i/25",
                     "createdAt": mins_ago(45), "labels": [{"name": "P1"}], "body": "Blocked by: #24\n"},
                    {"number": 26, "title": "Leaf in repo A", "url": "https://example.test/a/i/26",
                     "createdAt": mins_ago(40), "labels": [{"name": "P2"}, {"name": "status:\u9032\u884c\u4e2d"}],
                     "body": "## Allowed files\n- hold/blocked.py\n"},
                ],
            },
            "example-org/repo-b": {
                "issue open": [
                    # Claimed issue in repo-b with identical relative paths
                    {"number": 50, "title": "Leaf in repo B", "url": "https://example.test/b/i/50",
                     "createdAt": mins_ago(40), "labels": [{"name": "P2"}, {"name": "status:\u9032\u884c\u4e2d"}],
                     "body": "## Allowed files\n- README.md\n- package.json\n- script/\n"},
                ],
                "pr open": [
                    # Open PR in repo-b with identical relative paths
                    {"number": 60, "title": "PR in repo B", "url": "https://example.test/b/pull/60",
                     "createdAt": mins_ago(40), "isDraft": False, "mergeable": "MERGEABLE",
                     "files": [{"path": "README.md"}, {"path": "script/main.py"}]},
                ],
            },
        })
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("p0_overlap_downstream_starvation=0", cap)

    def test_bottleneck_check_reads_closed_p0_issue_labels_conflicting_open_and_open_first_order(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        gh_log = self.home / "bc-gh.log"
        self.github({
            "mingster/dotfiles": {
                "issue closed": [
                    {"number": 700, "title": "P0 bug", "url": "https://example.test/i/700",
                     "labels": [{"name": "P0"}]},
                ],
                "pr merged": [
                    # No P0 label on PR itself; P0 lives on closing issue #700
                    {"number": 701, "title": "fix: close p0 issue", "url": "https://example.test/pull/701",
                     "createdAt": mins_ago(90), "mergedAt": mins_ago(40), "labels": [],
                     "closingIssuesReferences": [{"url": "https://example.test/i/700"}]},
                ],
                "pr open": [
                    # Conflicting open P0 PR stuck >30m
                    {"number": 702, "title": "fix: conflicting p0", "url": "https://example.test/pull/702",
                     "headRefName": "dev/702", "mergeable": "CONFLICTING", "createdAt": mins_ago(45),
                     "isDraft": False, "labels": [{"name": "P0"}], "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#701": [],
                "mingster/dotfiles#702": [],
            },
        })
        state_path = self.home / "alerts.json"
        out = self._run_bottleneck_check(NOW, state_path, FAKE_GH_LOG=str(gh_log))
        self.assertEqual(out, "bottlenecks=2 new=2 escalation=sent")
        call = json.loads(self.call.read_text())
        option = dict(zip(call[2::2], call[3::2]))
        self.assertIn("mingster/dotfiles#701", option["--body"])
        self.assertIn("mingster/dotfiles#702", option["--body"])

        gh_lines = gh_log.read_text().splitlines()
        closed_cmd = [line for line in gh_lines if "issue list" in line and "--repo mingster/dotfiles" in line and "--state closed" in line]
        self.assertEqual(len(closed_cmd), 1)
        self.assertIn("--label P0", closed_cmd[0])
        self.assertIn("--limit 50", closed_cmd[0])

        api_calls = [line for line in gh_lines if line.startswith("api ")]
        self.assertEqual(len(api_calls), 2)
        self.assertIn("/issues/702/comments", api_calls[0])
        self.assertIn("/issues/701/comments", api_calls[1])

    def test_bottleneck_check_total_gh_failure_reports_unknown(self):
        self.github({"fail": ["mingster/dotfiles", "example-org/app"]})
        state_path = self.home / "alerts.json"
        out = self._run_bottleneck_check(NOW, state_path)
        self.assertEqual(out, "bottlenecks=unknown escalation=none")
        self.assertFalse(self.call.exists())
        self.assertFalse(state_path.exists())

        waived_only = (
            "FINDING receipt: /repo: abc01 touches .claude/agents/dev.md without an Owner-approved: trailer (edit)\n"
        )
        out_waived = self._run_bottleneck_check(NOW, state_path, audit=waived_only)
        self.assertEqual(out_waived, "bottlenecks=unknown escalation=none")
        out_clean = self._run_bottleneck_check(NOW, state_path, audit=CLEAN)
        self.assertEqual(out_clean, "bottlenecks=unknown escalation=none")

        tree = self.home / "dotfiles-bc-fail"
        (tree / "script").mkdir(parents=True)
        self.executable(tree / "script/team-audit.sh", "#!/usr/bin/env bash\nexit 99\n")
        (tree / "script/self-regression-daily-brief.py").symlink_to(SCRIPT)
        summary, log = self.home / "bc-fail-summary.txt", self.home / "bc-fail.log"
        proc = subprocess.run(
            ["bash", str(PRECHECK), "--bottleneck-check"],
            capture_output=True,
            text=True,
            timeout=60,
            env={
                **self.env,
                "DOTFILES": str(tree),
                "TEAM_AUDIT_DAILY_LOG": str(log),
                "AUTOMATION_TRACE_SUMMARY_FILE": str(summary),
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(summary.read_text().strip(), "bottlenecks=unknown escalation=none")
        log_text = log.read_text()
        self.assertIn("team-audit-bottleneck bottlenecks=unknown escalation=none", log_text)
        self.assertIn("HTTP 401: Bad credentials", log_text)
        self.assertNotIn("bottlenecks=0", log_text)

    def test_ready_floor_config_and_legacy_backlog_floor_warning(self):
        self.configure({
            "runs": [{"id": "run_1", "terminal": "term_1"}],
            "pr_watch": {"repos": ["example-org/app"]},
            "work_order": {"backlog_floor": 15},
            "issue_scan": {"backlog_refill_target": 24},
        })
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "--audit-exit", "0"],
            input=CLEAN,
            capture_output=True,
            text=True,
            timeout=60,
            env=self.env,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("ready_floor", proc.stderr)
        self.assertIn("backlog_floor", proc.stderr)
        cap = self.section(self.latest.read_text(), "Fleet capacity and bottlenecks")
        self.assertIn("Full capacity needs ready-for-agent at 12 or more.", cap)

    def test_ship_refused_prose_does_not_count_while_verdict_pass_notes_and_fail_still_count(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        sha = "e" * 40
        # Comments mentioning SHIP REFUSED in prose must not count as refusals, bounces, or detector hits.
        self.github({
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 731, "title": "fix: prose ship refused", "url": "https://example.test/pull/731",
                     "createdAt": mins_ago(40), "mergedAt": mins_ago(18), "closingIssuesReferences": []},
                    {"number": 732, "title": "fix: discussion ship refused", "url": "https://example.test/pull/732",
                     "createdAt": mins_ago(35), "mergedAt": mins_ago(13), "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#731": [
                    {
                        "created_at": mins_ago(25),
                        "body": (
                            f"Review: PASS head={sha} model=opus\n"
                            "Note: post-verdict prints SHIP REFUSED to the terminal only.\n"
                            "Touched script/tests/foo.test.ts outside Allowed files.\n"
                            "Redesign due: none"
                        ),
                    },
                    {"created_at": mins_ago(20), "body": f"Verdict: PASS head={sha} verifier=v1 author=b1"},
                ],
                "mingster/dotfiles#732": [
                    {
                        "created_at": mins_ago(20),
                        "body": "Discussion: SHIP REFUSED when mechanical redesign refused earlier.",
                    },
                ],
            },
        })
        cap_prose = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("PR bounces (24h): Checks: FAIL 0/2 PRs, PASS+NOTES 0/1 Verdict PRs.", cap_prose)
        self.assertNotIn("`pr_merge_tail_slow`", cap_prose)
        self.assertNotIn("SHIP REFUSED", cap_prose)
        self.assertIn("allowed_files_test_bounces=0", cap_prose)
        self.assertIn("mechanical_redesign_kills=0", cap_prose)

        # Negative path: Verdict: PASS+NOTES and Verdict: FAIL still count as today.
        self.github({
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 733, "title": "fix: verdict fail then pass", "url": "https://example.test/pull/733",
                     "createdAt": mins_ago(40), "mergedAt": mins_ago(18), "closingIssuesReferences": []},
                    {"number": 734, "title": "fix: verdict pass notes", "url": "https://example.test/pull/734",
                     "createdAt": mins_ago(35), "mergedAt": mins_ago(13), "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#733": [
                    {
                        "created_at": mins_ago(25),
                        "body": (
                            f"Verdict: FAIL head={sha} verifier=v1 author=b1\n"
                            "Touched script/tests/foo.test.ts outside Allowed files\n"
                            "Redesign due: mechanical fix broke seed assumptions"
                        ),
                    },
                    {"created_at": mins_ago(20), "body": f"Verdict: PASS head={sha} verifier=v1 author=b1"},
                ],
                "mingster/dotfiles#734": [
                    {"created_at": mins_ago(15), "body": f"Verdict: PASS+NOTES head={sha} verifier=v2 author=b2"},
                ],
            },
        })
        cap_verdicts = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("PR bounces (24h): Checks: FAIL 0/2 PRs, PASS+NOTES 1/2 Verdict PRs.", cap_verdicts)
        self.assertIn("`pr_merge_tail_slow`", cap_verdicts)
        self.assertIn("PASS+NOTES bounces on 1/2 Verdict PRs (50%)", cap_verdicts)
        self.assertIn("allowed_files_test_bounces=1", cap_verdicts)
        self.assertIn("mechanical_redesign_kills=1", cap_verdicts)

    def test_slow_p0_prs_reported_with_unknown_reviews_when_comments_cannot_be_read(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.github({
            "fail_api": [
                "mingster/dotfiles#851",
                "mingster/dotfiles#852",
                "mingster/dotfiles#853",
            ],
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 851, "title": "fix(p0): slow unread merged", "url": "https://example.test/pull/851",
                     "createdAt": mins_ago(90), "mergedAt": mins_ago(45), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                    {"number": 853, "title": "fix(p0): fast unread merged", "url": "https://example.test/pull/853",
                     "createdAt": mins_ago(50), "mergedAt": mins_ago(30), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                    {"number": 854, "title": "fix(p0): slow readable merged", "url": "https://example.test/pull/854",
                     "createdAt": mins_ago(80), "mergedAt": mins_ago(40), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                ],
                "pr open": [
                    {"number": 852, "title": "fix(p0): slow unread open", "url": "https://example.test/pull/852",
                     "headRefName": "dev/852", "mergeable": "MERGEABLE", "createdAt": mins_ago(50),
                     "isDraft": False, "labels": [{"name": "P0"}], "closingIssuesReferences": []},
                ],
            },
            "comments": {
                "mingster/dotfiles#854": [],
            },
        })
        cap = self.section(self.brief(CLEAN), "Fleet capacity and bottlenecks")
        self.assertIn("p0_cycle_time=3", cap)
        self.assertIn("[mingster/dotfiles#851](https://example.test/pull/851) fix(p0): slow unread merged (45m, unknown review FAIL)", cap)
        self.assertIn("[mingster/dotfiles#852](https://example.test/pull/852) fix(p0): slow unread open (50m, unknown review FAIL)", cap)
        self.assertIn("[mingster/dotfiles#854](https://example.test/pull/854) fix(p0): slow readable merged (40m, 0 review FAIL)", cap)
        self.assertNotIn("pull/853", cap)

        state_path = self.home / "alerts-unread-p0.json"
        out = self._run_bottleneck_check(NOW, state_path)
        self.assertEqual(out, "bottlenecks=3 new=3 escalation=sent")
        call = json.loads(self.call.read_text())
        option = dict(zip(call[2::2], call[3::2]))
        self.assertIn("mingster/dotfiles#851 (merged, 45m, unknown review FAIL)", option["--body"])
        self.assertIn("mingster/dotfiles#852 (open, 50m, unknown review FAIL)", option["--body"])
        self.assertIn("mingster/dotfiles#854 (merged, 40m, 0 review FAIL)", option["--body"])

        # Budget exhaustion during comment reads still reports slow merged and open P0 PRs as unknown.
        self.github({
            "sleep_api": 1.2,
            "mingster/dotfiles": {
                "pr merged": [
                    {"number": 861, "title": "fix(p0): budget merged", "url": "https://example.test/pull/861",
                     "createdAt": mins_ago(90), "mergedAt": mins_ago(45), "labels": [{"name": "P0"}],
                     "closingIssuesReferences": []},
                ],
                "pr open": [
                    {"number": 862, "title": "fix(p0): budget open", "url": "https://example.test/pull/862",
                     "headRefName": "dev/862", "mergeable": "MERGEABLE", "createdAt": mins_ago(50),
                     "isDraft": False, "labels": [{"name": "P0"}], "closingIssuesReferences": []},
                ],
            },
        })
        text_budget = self.brief(CLEAN, SELF_REGRESSION_GH_BUDGET="1.0")
        self.assertIn("limit for gh was used up", self.section(text_budget, "Degraded mode"))
        cap_budget = self.section(text_budget, "Fleet capacity and bottlenecks")
        self.assertIn("p0_cycle_time=2", cap_budget)
        self.assertIn("fix(p0): budget merged (45m, unknown review FAIL)", cap_budget)
        self.assertIn("fix(p0): budget open (50m, unknown review FAIL)", cap_budget)


if __name__ == "__main__":
    unittest.main()
