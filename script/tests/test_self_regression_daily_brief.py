"""Offline tests for script/self-regression-daily-brief.py and its daily precheck wiring (#2850).

Each test runs the real script in a temp HOME, with fake `gh` and `orca` commands first on PATH.
"""
from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import re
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
    m = re.match(r"^repos/([^/]+/[^/]+)/issues/(\\d+)/(comments|events)", endpoint)
    if not m:
        sys.exit(f"unexpected api endpoint: {{endpoint}}")
    repo, num, kind = m.group(1), m.group(2), m.group(3)
    fail_api = set(data.get("fail_api", []))
    if "*" in fail_api or repo in fail_api or f"{{repo}}#{{num}}" in fail_api or f"{{kind}}:{{repo}}#{{num}}" in fail_api:
        sys.exit("HTTP 502: Bad Gateway")
    print(json.dumps(data.get(kind, {{}}).get(f"{{repo}}#{{num}}", [])))
    sys.exit(0)
repo = args[args.index("--repo") + 1]
state = args[args.index("--state") + 1]
label = args[args.index("--label") + 1] if "--label" in args else None
limit = int(args[args.index("--limit") + 1]) if "--limit" in args else None
fail_keys = ["fail", "fail " + args[0] + " " + state]
if label:
    fail_keys.append("fail " + args[0] + " " + state + " " + label)
if any(repo in data.get(k, []) for k in fail_keys):
    sys.exit("HTTP 401: Bad credentials")
repo_data = data.get(repo, {{}})
key = args[0] + " " + state
rows = repo_data.get(key, [])
if label:
    want = label.lower()
    rows = [
        r for r in rows
        if any((l.get("name", "") if isinstance(l, dict) else str(l)).lower() == want for l in (r.get("labels") or []))
    ]
if limit is not None:
    rows = rows[:limit]
print(json.dumps(rows))
"""
FAKE_ORCA = """#!{python}
import json, os, sys
args = sys.argv[1:]
if os.environ.get("FAKE_ORCA_FAIL"):
    sys.exit("run_not_found")
if "--type" in args:
    msg_type = args[args.index("--type") + 1]
    if msg_type == "escalation" and "--dispatch-id" not in args:
        sys.exit("escalation requires --dispatch-id (#2297)")
json.dump(args, open(os.environ["FAKE_ORCA_CALL"], "w"))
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
        self.assertIn("PR bounces (24h): Checks: FAIL 1/3 PRs, PASS+NOTES/SHIP REFUSED 1/3 Verdict PRs.", cap)
        self.assertIn("`pr_merge_tail_slow`", cap)
        self.assertIn("LastGate->Merge median 10m, P90 15m (n=3)", cap)
        self.assertIn("PASS+NOTES/SHIP REFUSED bounces on 1/3 Verdict PRs (33%)", cap)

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
        self.assertIn("PASS+NOTES/SHIP REFUSED bounces on 1/2 Verdict PRs (50%)", cap_bounce)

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

    def bottleneck_check(self, extra_args=(), **env):
        cmd = [sys.executable, str(SCRIPT), "--bottleneck-check", *extra_args]
        proc = subprocess.run(cmd, capture_output=True, text=True, env={**self.env, **env}, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout.strip(), proc.stderr.strip()

    def test_receipt_waiver_drops_role_noise_but_keeps_owner_only_paths(self):
        audit = "\n".join([
            "FINDING receipt: /repo: aaa1111 touches templates/agent-team/.claude/agents without an Owner-approved: trailer (update role)",
            "FINDING receipt: /proj: bbb2222 touches .claude/agents without an Owner-approved: trailer (sync role)",
            "FINDING receipt: /repo: ccc3333 touches docs/agents/team.md without an Owner-approved: trailer (doc edit)",
            "FINDING receipt: /repo: ddd4444 touches .claude/hooks/guard-bash.py without an Owner-approved: trailer (hook edit)",
            "FINDING receipt: /repo: eee5555 touches .claude/settings.json without an Owner-approved: trailer (settings edit)",
            "FINDING receipt: /repo: fff6666 touches bin/owner-approve.sh without an Owner-approved: trailer (approve edit)",
            "FINDING receipt: /repo: 1117777 touches script/lib/protected-paths.sh without an Owner-approved: trailer (guard edit)",
            "FINDING receipt: /repo: 2228888 touches .claude/agents/dev.md and .claude/hooks/rule-checks.py without an Owner-approved: trailer (mixed)",
            "## Auto-file summary (x, repo=o/r, dry_run=no)",
            "AUTO-FILE DIGEST-ONLY receipt (receipt:role): /repo: aaa1111 touches templates/agent-team/.claude/agents without an Owner-approved: trailer (needs-elon)",
            "AUTO-FILE DIGEST-ONLY receipt (receipt:hook): /repo: ddd4444 touches .claude/hooks/guard-bash.py without an Owner-approved: trailer (needs-elon)",
        ]) + "\n"
        text = self.brief(audit)
        found = self.section(text, "Findings today")
        self.assertTrue(found.startswith("Findings today: 5 findings\n"), found)
        for waived in ("aaa1111", "bbb2222", "ccc3333"):
            self.assertNotIn(waived, found)
        for kept in ("ddd4444", "eee5555", "fff6666", "1117777", "2228888"):
            self.assertIn(kept, found)
        suppressed = self.section(text, "Suppressed")
        self.assertNotIn("aaa1111", suppressed)
        self.assertIn("ddd4444", suppressed)

    def test_active_cooldown_breach_and_rate_capped_outlier_surface_in_bottlenecks(self):
        audit = "\n".join([
            "FINDING pipeline-sla: checks_latency (P1): p95=14.33m",
            "FINDING ci-perf: single_test_file_outlier breach (P2): pr-review.test.sh 142s",
            "## Auto-file summary (x, repo=o/r, dry_run=no)",
            "AUTO-FILE COOLDOWN pipeline-sla:checks_latency: closed at 2026-12-30T00:00:00Z (24h cooldown active)",
            "AUTO-FILE RATE-CAP ci-perf:single_test_file_outlier: skipped (24h cap 2/2 reached)",
        ]) + "\n"
        cap = self.section(self.brief(audit), "Fleet capacity and bottlenecks")
        self.assertIn("`active_breach_in_cooldown`", cap)
        self.assertIn("pipeline-sla:checks_latency", cap)
        self.assertIn("`single_test_file_outlier`", cap)
        self.assertIn("surfaced past 24h rate-cap during CI latency breach", cap)

    def test_bottleneck_check_clean_run_sends_zero_alerts(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.github({
            "mingster/dotfiles": {
                "issue open": [
                    {**issue(1, "fast P0", hours=0.2, label="P0"), "createdAt": mins_ago(10),
                     "labels": [{"name": "P0"}, {"name": "ready-for-agent"}], "body": "## Allowed files\n- src/a.py\n"},
                ],
                "pr open": [
                    {"number": 10, "title": "fast P0 pr", "url": "https://example.test/pull/10",
                     "headRefName": "dev/10", "headRefOid": "aaaa" * 10, "mergeable": "MERGEABLE",
                     "createdAt": mins_ago(15), "isDraft": False, "labels": [{"name": "P0"}], "body": "Closes #1"},
                ],
            },
            "comments": {
                "mingster/dotfiles#10": [
                    {"created_at": mins_ago(5), "body": "Checks: PASS head=" + "a" * 40},
                    {"created_at": mins_ago(4), "body": "Review: PASS head=" + "a" * 40 + " model=opus"},
                ],
            },
        })
        out, _ = self.bottleneck_check()
        self.assertEqual(out, "breaches=0 fresh=0 notice=clean")
        self.assertFalse(self.call.exists())

    def test_bottleneck_check_four_detectors_top3_format_and_dedup(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        sha = "a" * 40
        sha2 = "b" * 40
        self.github({
            "mingster/dotfiles": {
                "issue open": [
                    # #100: P0 unblocker waiting 40m behind claimed leaf #102 on src/core.py -> starvation
                    {**issue(100, "P0 unblocker", label="P0"), "createdAt": mins_ago(40),
                     "labels": [{"name": "P0"}, {"name": "ready-for-agent"}],
                     "body": "## Allowed files\n- src/core.py\n"},
                    {**issue(101, "downstream dep", label="P1"), "createdAt": mins_ago(35),
                     "labels": [{"name": "P1"}, {"name": "blocked"}], "body": "Blocked by: #100"},
                    {**issue(102, "claimed leaf", label="P2"), "createdAt": mins_ago(45),
                     "labels": [{"name": "P2"}, {"name": "status:\u9032\u884c\u4e2d"}],
                     "body": "## Allowed files\n- src/core.py\n"},
                ],
                "issue closed": [
                    # #200: closed P0 issue; merged PR #201 has NO P0 label itself -> still detected as P0!
                    {**issue(200, "closed P0 bug", hours=1, label="P0"), "labels": [{"name": "P0"}]},
                ],
                "pr open": [
                    {"number": 301, "title": "slow open P0", "url": "https://example.test/pull/301",
                     "headRefName": "dev/301", "headRefOid": sha, "mergeable": "MERGEABLE",
                     "createdAt": mins_ago(45), "isDraft": False, "labels": [{"name": "P0"}], "body": ""},
                ],
                "pr merged": [
                    {"number": 201, "title": "fix closed P0", "url": "https://example.test/pull/201",
                     "createdAt": mins_ago(50), "mergedAt": mins_ago(10), "labels": [],
                     "body": "Closes #200", "closingIssuesReferences": [{"number": 200}]},
                ],
                "pr closed": [
                    {"number": 401, "title": "killed mechanical PR", "url": "https://example.test/pull/401",
                     "createdAt": mins_ago(80), "closedAt": mins_ago(20), "labels": [], "body": ""},
                ],
            },
            "comments": {
                "mingster/dotfiles#301": [
                    {"created_at": mins_ago(30), "body": f"Checks: PASS head={sha}"},
                    {"created_at": mins_ago(20), "body": f"Checks: PASS head={sha}"},
                    {"created_at": mins_ago(10), "body": f"Checks: PASS head={sha}"},
                ],
                "mingster/dotfiles#201": [
                    {"created_at": mins_ago(30), "body": f"Review: FAIL head={sha2}\nOutside Allowed files: tests/seed.test.ts"},
                    {"created_at": mins_ago(20), "body": f"Review: FAIL head={sha2}\nAnother rework"},
                ],
                "mingster/dotfiles#401": [
                    {"created_at": mins_ago(30), "body": f"Review: FAIL head={sha2}\nClass: mechanical\nRedesign due: second FAIL"},
                ],
            },
        })
        state_file = self.home / "dedup.json"
        out1, _ = self.bottleneck_check(("--state-file", str(state_file)))
        self.assertTrue(out1.startswith("breaches=6 fresh=6 notice=sent"), out1)
        call = json.loads(self.call.read_text())
        opts = dict(zip(call[2::2], call[3::2]))
        # Must use --type status with [URGENT self-regression] subject prefix (#2297).
        self.assertEqual(opts["--type"], "status")
        self.assertTrue(opts["--subject"].startswith("[URGENT self-regression]"), opts["--subject"])
        body_lines = opts["--body"].splitlines()
        self.assertLessEqual(len(body_lines), 15, opts["--body"])
        # Top 3 sends open P0 #301, active starvation #100, and mechanical kill #401 ahead of merged historical P0 #201.
        self.assertIn("p0_cycle_time", opts["--body"])
        self.assertIn("#301", opts["--body"])
        self.assertIn("p0_overlap_downstream_starvation", opts["--body"])
        self.assertIn("#100", opts["--body"])
        self.assertIn("mechanical_redesign_kills", opts["--body"])

        # Second run within cooldown: the 3 already-alerted items are deduped; remaining 3 fresh items send (including merged #201).
        self.call.unlink()
        out2, _ = self.bottleneck_check(("--state-file", str(state_file)))
        self.assertTrue(out2.startswith("breaches=6 fresh=3 notice=sent"), out2)
        call2 = json.loads(self.call.read_text())
        opts2 = dict(zip(call2[2::2], call2[3::2]))
        self.assertIn("allowed_files_test_bounces", opts2["--body"])
        self.assertIn("duplicate_head_checks_per_sha", opts2["--body"])
        self.assertIn("#201", opts2["--body"])
        self.assertIn("audit why this merged P0", opts2["--body"])

        # Third run within cooldown: all 6 are deduped -> zero alerts sent!
        self.call.unlink()
        out3, _ = self.bottleneck_check(("--state-file", str(state_file)))
        self.assertEqual(out3, "breaches=6 fresh=0 notice=deduped")
        self.assertFalse(self.call.exists())

        # After cooldown expires (cooldown=0): re-alerts cleanly.
        out4, _ = self.bottleneck_check(("--state-file", str(state_file), "--cooldown-seconds", "0"))
        self.assertTrue(out4.startswith("breaches=6 fresh=6 notice=sent"), out4)
        self.assertTrue(self.call.exists())

    def test_bottleneck_check_open_p0_not_crowded_out_and_p0_pr_ahead_of_sample_cap(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        # 60 newer non-P0 open issues ahead of P0 issue #5 + 25 older non-P0 open PRs ahead of P0 PR #999.
        non_p0_issues = [issue(1000 + i, f"non-p0 {i}", hours=1, label="P2") for i in range(60)]
        p0_issue = {**issue(5, "critical P0", hours=5, label="P0"), "labels": [{"name": "P0"}]}
        non_p0_prs = [
            {"number": 2000 + i, "title": f"old p2 pr {i}", "url": f"https://example.test/pull/{2000 + i}",
             "headRefName": f"dev/{2000 + i}", "headRefOid": "1" * 40, "mergeable": "MERGEABLE",
             "createdAt": mins_ago(120 + i), "isDraft": False, "labels": [{"name": "P2"}], "body": ""}
            for i in range(25)
        ]
        # P0 PR #999 has NO P0 label of its own (only Closes #5) and is only 20m old, but has 2 Review: FAIL rounds!
        p0_pr = {
            "number": 999, "title": "fix #5", "url": "https://example.test/pull/999",
            "headRefName": "dev/999", "headRefOid": "2" * 40, "mergeable": "MERGEABLE",
            "createdAt": mins_ago(20), "isDraft": False, "labels": [], "body": "Closes #5",
        }
        self.github({
            "mingster/dotfiles": {
                "issue open": [*non_p0_issues, p0_issue],
                "pr open": [*non_p0_prs, p0_pr],
            },
            "comments": {
                "mingster/dotfiles#999": [
                    {"created_at": mins_ago(15), "body": "Review: FAIL head=" + "2" * 40},
                    {"created_at": mins_ago(10), "body": "Review: FAIL head=" + "2" * 40},
                ],
            },
        })
        out, _ = self.bottleneck_check()
        self.assertEqual(out, "breaches=1 fresh=1 notice=sent")
        body = json.loads(self.call.read_text())
        self.assertIn("#999", " ".join(body))
        self.assertIn("2 review rework rounds", " ".join(body))

    def test_bottleneck_check_truncation_and_gh_errors_report_degraded_never_clean(self):
        # 1. Open P0 query hits limit 200 -> notice=degraded (never clean).
        self.github({
            "mingster/dotfiles": {
                "issue open": [{**issue(i + 1, f"p0 {i}", hours=0.1, label="P0"), "labels": [{"name": "P0"}]} for i in range(205)],
            },
        })
        out_p0, err_p0 = self.bottleneck_check()
        self.assertEqual(out_p0, "breaches=0 fresh=0 notice=degraded")
        self.assertIn("hit the 200 row limit", err_p0)
        self.assertFalse(self.call.exists())

        # 2. Closed P0 query hits limit 100 -> notice=degraded (never clean).
        self.github({
            "mingster/dotfiles": {
                "issue closed": [{**issue(i + 1, f"closed p0 {i}", hours=0.5, label="P0"), "labels": [{"name": "P0"}]} for i in range(105)],
            },
        })
        out_cp0, err_cp0 = self.bottleneck_check()
        self.assertEqual(out_cp0, "breaches=0 fresh=0 notice=degraded")
        self.assertIn("hit the 100 row limit", err_cp0)

        # 3. General open issues query hits limit 500 -> notice=degraded (never clean).
        self.github({
            "mingster/dotfiles": {
                "issue open": [issue(i + 1, f"open {i}", hours=1, label="P2") for i in range(505)],
            },
        })
        out_open, err_open = self.bottleneck_check()
        self.assertEqual(out_open, "breaches=0 fresh=0 notice=degraded")
        self.assertIn("hit the 500 row limit", err_open)

        # 4. gh failure (401) -> notice=degraded (never clean).
        self.github({"fail": ["mingster/dotfiles", "example-org/app"]})
        out_fail, err_fail = self.bottleneck_check()
        self.assertEqual(out_fail, "breaches=0 fresh=0 notice=degraded")
        self.assertIn("Bad credentials", err_fail)

    def test_bottleneck_check_comment_failure_still_alerts_known_slow_p0_pr(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.github({
            "fail_api": ["*"],
            "mingster/dotfiles": {
                "pr open": [
                    {"number": 777, "title": "stuck P0", "url": "https://example.test/pull/777",
                     "headRefName": "dev/777", "headRefOid": "c" * 40, "mergeable": "MERGEABLE",
                     "createdAt": mins_ago(45), "isDraft": False, "labels": [{"name": "P0"}], "body": ""},
                ],
            },
        })
        out, _ = self.bottleneck_check()
        self.assertEqual(out, "breaches=1 fresh=1 notice=sent degraded=1")
        call = json.loads(self.call.read_text())
        opts = dict(zip(call[2::2], call[3::2]))
        self.assertIn("#777", opts["--body"])
        self.assertIn("Degraded:", opts["--body"])

    def test_precheck_bottleneck_check_flag_and_usage(self):
        tree = self.home / "dotfiles"
        (tree / "script").mkdir(parents=True)
        # Stub team-audit.sh that fails loudly if ever called in --bottleneck-check mode.
        self.executable(tree / "script/team-audit.sh", "#!/usr/bin/env bash\necho SHOULD_NOT_RUN >&2\nexit 99\n")
        (tree / "script/self-regression-daily-brief.py").symlink_to(SCRIPT)
        summary, log = self.home / "bn-summary.txt", self.home / "bn.log"

        # --help lists --bottleneck-check
        hproc = subprocess.run(["bash", str(PRECHECK), "--help"], capture_output=True, text=True, timeout=15)
        self.assertEqual(hproc.returncode, 0)
        self.assertIn("--bottleneck-check", hproc.stdout)

        # Invalid arg exits 2
        bproc = subprocess.run(["bash", str(PRECHECK), "--unknown"], capture_output=True, text=True, timeout=15)
        self.assertEqual(bproc.returncode, 2)

        # --bottleneck-check skips team-audit.sh and logs clean result
        proc = subprocess.run(
            ["bash", str(PRECHECK), "--bottleneck-check"],
            capture_output=True, text=True, timeout=30,
            env={**self.env, "DOTFILES": str(tree), "TEAM_AUDIT_DAILY_LOG": str(log),
                 "AUTOMATION_TRACE_SUMMARY_FILE": str(summary)},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(summary.read_text().strip(), "bottleneck-check: breaches=0 fresh=0 notice=clean")
        self.assertNotIn("SHOULD_NOT_RUN", log.read_text())

    def test_receipt_waiver_inspects_real_git_commits_for_mixed_owner_only_paths(self):
        repo = self.home / "real-repo"
        (repo / "templates/agent-team/.claude/agents").mkdir(parents=True)
        (repo / ".claude/hooks").mkdir(parents=True)
        (repo / "script/lib").mkdir(parents=True)
        git_env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                   "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
        def git(*args):
            p = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, env=git_env, check=True)
            return p.stdout.strip()
        git("init", "-q")
        (repo / "README.md").write_text("init\n")
        git("add", "-A"); git("commit", "-qm", "base")

        # Commit A: role-only edit -> MUST be waived.
        (repo / "templates/agent-team/.claude/agents/dev.md").write_text("role v1\n")
        git("add", "-A"); git("commit", "-qm", "update dev role")
        sha_role = git("rev-parse", "--short", "HEAD")

        # Commit B: touches BOTH role file AND .claude/hooks/guard-bash.py, with innocent subject (no mention of hooks).
        (repo / "templates/agent-team/.claude/agents/dev.md").write_text("role v2\n")
        (repo / ".claude/hooks/guard-bash.py").write_text("print('hook')\n")
        git("add", "-A"); git("commit", "-qm", "update dev prompt")
        sha_mixed_hook = git("rev-parse", "--short", "HEAD")

        # Commit C: touches BOTH role file AND script/lib/protected-paths.sh, with innocent subject.
        (repo / "templates/agent-team/.claude/agents/dev.md").write_text("role v3\n")
        (repo / "script/lib/protected-paths.sh").write_text("# guard\n")
        git("add", "-A"); git("commit", "-qm", "minor tweak")
        sha_mixed_guard = git("rev-parse", "--short", "HEAD")

        audit = "\n".join([
            f"FINDING receipt: {repo}: {sha_role} touches templates/agent-team/.claude/agents without an Owner-approved: trailer (update dev role)",
            f"FINDING receipt: {repo}: {sha_mixed_hook} touches templates/agent-team/.claude/agents without an Owner-approved: trailer (update dev prompt)",
            f"FINDING receipt: {repo}: {sha_mixed_guard} touches templates/agent-team/.claude/agents without an Owner-approved: trailer (minor tweak)",
            "## Auto-file summary (x, repo=o/r, dry_run=no)",
            f"AUTO-FILE DIGEST-ONLY receipt (receipt:r1): {repo}: {sha_role} touches templates/agent-team/.claude/agents without an Owner-approved: trailer (needs-elon)",
            f"AUTO-FILE DIGEST-ONLY receipt (receipt:r2): {repo}: {sha_mixed_hook} touches templates/agent-team/.claude/agents without an Owner-approved: trailer (needs-elon)",
        ]) + "\n"
        text = self.brief(audit)
        found = self.section(text, "Findings today")
        self.assertTrue(found.startswith("Findings today: 2 findings\n"), found)
        self.assertNotIn(sha_role, found)
        self.assertIn(sha_mixed_hook, found)
        self.assertIn(".claude/hooks/guard-bash.py", found)
        self.assertIn(sha_mixed_guard, found)
        self.assertIn("script/lib/protected-paths.sh", found)
        self.assertIn("Waived role/agent-guide receipts (2026-11-28 owner waiver): 1.", found)
        suppressed = self.section(text, "Suppressed")
        self.assertNotIn(sha_role, suppressed)
        self.assertIn(sha_mixed_hook, suppressed)

    def test_third_patch_allowed_and_review_pass_prose_do_not_false_fire(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        sha = "d" * 40
        self.github({
            "mingster/dotfiles": {
                "pr open": [
                    {"number": 510, "title": "fix: active rework", "url": "https://example.test/pull/510",
                     "headRefName": "dev/510", "headRefOid": sha, "mergeable": "MERGEABLE",
                     "createdAt": mins_ago(20), "isDraft": False, "labels": [{"name": "P2"}], "body": ""},
                ],
            },
            "comments": {
                "mingster/dotfiles#510": [
                    {"created_at": mins_ago(15), "body": (
                        f"Review: FAIL head={sha}\nClass: mechanical\n"
                        "Third patch allowed: one more fix on this PR. The next FAIL is Redesign due."
                    )},
                    {"created_at": mins_ago(10), "body": (
                        f"Review: PASS head={sha}\n"
                        "Stays in Allowed files, tests fine, nothing out of scope."
                    )},
                ],
            },
        })
        out, _ = self.bottleneck_check()
        self.assertEqual(out, "breaches=0 fresh=0 notice=clean")
        self.assertFalse(self.call.exists())

    def test_top3_ranks_worst_open_p0_ahead_of_merged_and_name_order(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        merged_p0s = [
            {"number": 100 + i, "title": f"merged p0 {i}", "url": f"https://example.test/pull/{100 + i}",
             "createdAt": mins_ago(200 + i * 10), "mergedAt": mins_ago(60), "labels": [{"name": "P0"}], "body": ""}
            for i in range(6)
        ]
        open_p0s = [
            {"number": 200, "title": "open p0 40m", "url": "https://example.test/pull/200",
             "headRefName": "dev/200", "headRefOid": "1" * 40, "mergeable": "MERGEABLE",
             "createdAt": mins_ago(40), "isDraft": False, "labels": [{"name": "P0"}], "body": ""},
            # Sorts LAST by PR number (#999), but stuck for 600m (10h) -> MUST be #1 in Top 3!
            {"number": 999, "title": "open p0 stuck 10h", "url": "https://example.test/pull/999",
             "headRefName": "dev/999", "headRefOid": "2" * 40, "mergeable": "MERGEABLE",
             "createdAt": mins_ago(600), "isDraft": False, "labels": [{"name": "P0"}], "body": ""},
        ]
        self.github({
            "mingster/dotfiles": {
                "pr open": open_p0s,
                "pr merged": merged_p0s,
                "issue open": [
                    {**issue(800, "P0 unblocker", label="P0"), "createdAt": mins_ago(50),
                     "labels": [{"name": "P0"}, {"name": "ready-for-agent"}], "body": "## Allowed files\n- src/x.py\n"},
                    {**issue(801, "blocked child", label="P1"), "createdAt": mins_ago(45),
                     "labels": [{"name": "P1"}, {"name": "blocked"}], "body": "Blocked by: #800"},
                    {**issue(802, "claimed leaf", label="P2"), "createdAt": mins_ago(55),
                     "labels": [{"name": "P2"}, {"name": "status:\u9032\u884c\u4e2d"}], "body": "## Allowed files\n- src/x.py\n"},
                ],
            },
        })
        out, _ = self.bottleneck_check()
        self.assertTrue(out.startswith("breaches=9 fresh=9 notice=sent"), out)
        opts = dict(zip(*[iter(json.loads(self.call.read_text())[2:])] * 2))
        lines = [ln for ln in opts["--body"].splitlines() if re.match(r"^[1-3]\. ", ln)]
        self.assertEqual(len(lines), 3, opts["--body"])
        self.assertIn("#999", lines[0])
        self.assertIn("#200", lines[1])
        self.assertIn("#800", lines[2])

    def test_starvation_uses_ready_at_from_events_and_ignores_red_gate_and_cross_repo(self):
        mins_ago = lambda m: (NOW - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.github({
            "mingster/dotfiles": {
                "issue open": [
                    # #10: created 3 days ago, labeled ready-for-agent 1m ago -> NOT starved!
                    {**issue(10, "old issue just made ready", label="P0"), "createdAt": mins_ago(4320),
                     "labels": [{"name": "P0"}, {"name": "ready-for-agent"}], "body": "## Allowed files\n- src/s.py\n"},
                    {**issue(11, "dep of 10", label="P1"), "createdAt": mins_ago(100),
                     "labels": [{"name": "P1"}, {"name": "blocked"}], "body": "Blocked by: #10"},
                    # #20: created 3 days ago, labeled ready-for-agent 25m ago -> STARVED (waiting 25m, NOT 4320m!)
                    {**issue(20, "ready 25m ago", label="P0"), "createdAt": mins_ago(4320),
                     "labels": [{"name": "P0"}, {"name": "ready-for-agent"}], "body": "## Allowed files\n- src/s.py\n"},
                    {**issue(21, "dep of 20", label="P1"), "createdAt": mins_ago(100),
                     "labels": [{"name": "P1"}, {"name": "blocked"}], "body": "Blocked by: #20"},
                    # #30: only referenced by "Blocked by: red gate #30" and "Blocked by: other/repo#30" -> NOT starved!
                    {**issue(30, "not really blocking", label="P0"), "createdAt": mins_ago(100),
                     "labels": [{"name": "P0"}, {"name": "ready-for-agent"}], "body": "## Allowed files\n- src/s.py\n"},
                    {**issue(31, "red gate and cross-repo", label="P1"), "createdAt": mins_ago(90),
                     "labels": [{"name": "P1"}, {"name": "blocked"}],
                     "body": "Blocked by: red gate #30\nBlocked by: other/repo#30"},
                    # Claimed leaf overlapping src/s.py
                    {**issue(99, "claimed leaf", label="P2"), "createdAt": mins_ago(200),
                     "labels": [{"name": "P2"}, {"name": "status:\u9032\u884c\u4e2d"}], "body": "## Allowed files\n- src/s.py\n"},
                ],
            },
            "events": {
                "mingster/dotfiles#10": [{"event": "labeled", "label": {"name": "ready-for-agent"}, "created_at": mins_ago(1)}],
                "mingster/dotfiles#20": [{"event": "labeled", "label": {"name": "ready-for-agent"}, "created_at": mins_ago(25)}],
            },
        })
        out, _ = self.bottleneck_check()
        self.assertEqual(out, "breaches=1 fresh=1 notice=sent")
        body = dict(zip(*[iter(json.loads(self.call.read_text())[2:])] * 2))["--body"]
        self.assertIn("#20", body)
        self.assertIn("waiting 25m", body)
        self.assertNotIn("4320m", body)
        self.assertNotIn("#10", body)
        self.assertNotIn("#30", body)

    def test_daily_mode_notes_closed_pr_read_failure(self):
        self.github({"fail pr closed": ["mingster/dotfiles"]})
        text = self.brief(CLEAN)
        self.assertIn("closed PRs in mingster/dotfiles were not read", self.section(text, "Degraded mode"))


if __name__ == "__main__":
    unittest.main()
