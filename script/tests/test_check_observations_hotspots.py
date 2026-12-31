"""Offline unit tests for script/check-observations-hotspots.py (#2775)."""
from __future__ import annotations

import json
import os
import pathlib
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "script" / "check-observations-hotspots.py"
BRIEF_LINT = ROOT / "script" / "brief-lint.sh"


def _run_cli(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def _write_fake_gh(path: pathlib.Path, state_file: pathlib.Path) -> None:
    """Create a stateful offline gh stub that records all invocations."""
    code = f"""#!/usr/bin/env python3
import json, pathlib, sys

STATE = pathlib.Path({str(state_file)!r})
data = json.loads(STATE.read_text(encoding="utf-8"))
data["calls"].append(sys.argv[1:])

args = sys.argv[1:]
def flag_val(name, default=""):
    if name in args:
        i = args.index(name)
        if i + 1 < len(args):
            return args[i + 1]
    return default

def flag_vals(name):
    out = []
    for i, a in enumerate(args):
        if a == name and i + 1 < len(args):
            out.append(args[i + 1])
    return out

if args[:2] == ["issue", "view"]:
    num = int(args[2])
    STATE.write_text(json.dumps(data), encoding="utf-8")
    for issue in data["issues"]:
        if issue["number"] == num:
            print(json.dumps({{
                "number": issue["number"],
                "state": issue.get("state", "OPEN"),
                "closedAt": issue.get("closedAt"),
            }}))
            sys.exit(0)
    print("issue not found", file=sys.stderr)
    sys.exit(1)

if args[:2] == ["issue", "list"]:
    want_state = flag_val("--state", "open").upper()
    search = flag_val("--search", "")
    STATE.write_text(json.dumps(data), encoding="utf-8")
    matches = []
    for issue in data["issues"]:
        if issue.get("state", "OPEN").upper() != want_state:
            continue
        if search:
            needle = search.split('" in:title')[0].lstrip('"')
            if needle and needle != issue["title"]:
                continue
        matches.append({{
            "number": issue["number"],
            "title": issue["title"],
            "closedAt": issue.get("closedAt"),
        }})
    print(json.dumps(matches))
    sys.exit(0)

if args[:2] == ["issue", "create"]:
    title = flag_val("--title")
    labels = flag_vals("--label")
    body_file = flag_val("--body-file")
    body = pathlib.Path(body_file).read_text(encoding="utf-8") if body_file else ""
    fail_titles = data.get("fail_create_titles", [])
    if title in fail_titles:
        STATE.write_text(json.dumps(data), encoding="utf-8")
        print("simulated gh create failure", file=sys.stderr)
        sys.exit(1)
    num = int(data["next_number"])
    data["next_number"] = num + 1
    data["issues"].append({{
        "number": num,
        "title": title,
        "labels": labels,
        "body": body,
        "state": "OPEN",
        "closedAt": None,
    }})
    data["created"].append({{"number": num, "title": title, "labels": labels, "body": body}})
    STATE.write_text(json.dumps(data), encoding="utf-8")
    print(f"https://github.com/mingster/dotfiles/issues/{{num}}")
    sys.exit(0)

STATE.write_text(json.dumps(data), encoding="utf-8")
print(f"unexpected gh args: {{args}}", file=sys.stderr)
sys.exit(2)
"""
    path.write_text(code, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


def _init_fake_gh(tmp: pathlib.Path, *, issues=None, next_number=100, fail_create_titles=None):
    gh_state = tmp / "gh-state.json"
    gh_state.write_text(
        json.dumps({
            "next_number": next_number,
            "issues": list(issues or []),
            "created": [],
            "calls": [],
            "fail_create_titles": list(fail_create_titles or []),
        }),
        encoding="utf-8",
    )
    gh_bin = tmp / "fake-gh"
    _write_fake_gh(gh_bin, gh_state)
    return gh_bin, gh_state


def _write_lines(path: pathlib.Path, count: int, line_text: str = "x = 1") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(f"{line_text}  # {i}\n" for i in range(1, count + 1)), encoding="utf-8")


class TestPromoteObservations(unittest.TestCase):
    NOW = "2026-12-20T12:00:00Z"

    def test_dry_run_filters_rows_produces_valid_brief_and_never_writes_or_calls_gh(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            tsv = tmp / "team-observations.tsv"
            state = tmp / "auto-file.json"
            original = "\n".join([
                "date\tfinding\tevidence\tcount\tfix_ticket\tstatus",
                "",
                "2026-12-18\tlow-count-item\tPR #1\t1\t-\topen",
                "2026-12-18\tclosed-item\tPR #2\t4\t-\tclosed",
                "2026-12-18\talready-linked\tPR #3\t5\t#99\topen",
                "2026-12-18\tmissing-status\tPR #4\t3\t-",
                "only-two-columns\tbad",
                "2026-12-18\tbad-count\tPR #5\tabc\t-\topen",
                "2026-12-18\t\tPR #6\t3\t-\topen",
                "2026-12-19\trepeated-alpha\tPR #10, PR #11\t3\t-\topen",
                "2026-12-19\trepeated-beta\tPR #12\t2\t\topen",
                "2026-12-19\trepeated-alpha\tPR #13\t2\t-\topen",
            ]) + "\n"
            tsv.write_text(original, encoding="utf-8")

            gh_bin, gh_state = _init_fake_gh(tmp)
            proc = _run_cli(
                "--promote-observations",
                "--tsv", str(tsv),
                "--state-file", str(state),
                "--gh-bin", str(gh_bin),
                "--now", self.NOW,
                "--json",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)

            self.assertTrue(payload["dry_run"])
            self.assertEqual(len(payload["promoted"]), 2)
            self.assertEqual([p["finding"] for p in payload["promoted"]], ["repeated-alpha", "repeated-beta"])
            self.assertEqual(payload["promoted"][0]["count"], 3)
            self.assertEqual(payload["promoted"][0]["action"], "would_file")
            self.assertEqual(payload["promoted"][0]["labels"], ["P1", "ready-for-agent", "role:ops", "size:S"])
            self.assertEqual(len(payload["malformed"]), 3)

            skip_reasons = {s["finding"]: s["reason"] for s in payload["skipped"]}
            self.assertEqual(skip_reasons["low-count-item"], "count=1<2")
            self.assertEqual(skip_reasons["closed-item"], "status=closed")
            self.assertEqual(skip_reasons["already-linked"], "already_linked=#99")
            self.assertEqual(skip_reasons["missing-status"], "status=missing")

            # Verify zero writes and zero gh calls.
            self.assertEqual(tsv.read_text(encoding="utf-8"), original)
            self.assertFalse(state.exists())
            gh_data = json.loads(gh_state.read_text(encoding="utf-8"))
            self.assertEqual(gh_data["calls"], [])

            # Verify generated /correct brief passes brief-lint.sh.
            if BRIEF_LINT.is_file():
                body_path = tmp / "brief.md"
                body_path.write_text(payload["promoted"][0]["body"], encoding="utf-8")
                lint = subprocess.run(
                    [
                        "bash", str(BRIEF_LINT),
                        "--issue-body",
                        "--labels", ",".join(payload["promoted"][0]["labels"]),
                        str(body_path), str(ROOT),
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(lint.returncode, 0, f"brief-lint failed: {lint.stdout} {lint.stderr}")

    def test_apply_creates_issues_caps_at_two_and_atomically_updates_col5(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            tsv = tmp / "team-observations.tsv"
            state = tmp / "auto-file.json"
            lines = [
                "date\tfinding\tevidence\tcount\tfix_ticket\tstatus\r\n",
                "\n",
                "2026-12-18\tthird-item\tPR #30\t2\t-\topen\textra-col\n",
                "2026-12-19\ttop-item\tPR #10, PR #11\t5\t-\topen\textra-keep\r\n",
                "bad-row-only-one-col\n",
                "2026-12-19\tsecond-item\tPR #20\t3\t\topen\n",
                "2026-12-19\tsingle-hit\tPR #99\t1\t-\topen\n",
            ]
            tsv.write_bytes("".join(lines).encode("utf-8"))
            gh_bin, gh_state = _init_fake_gh(tmp, next_number=501)

            proc = _run_cli(
                "--promote-observations",
                "--apply",
                "--tsv", str(tsv),
                "--state-file", str(state),
                "--gh-bin", str(gh_bin),
                "--max-per-run", "2",
                "--now", self.NOW,
                "--json",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)
            self.assertFalse(payload["dry_run"])
            self.assertEqual(
                [(p["finding"], p["fix_ticket"]) for p in payload["promoted"]],
                [("top-item", "#501"), ("second-item", "#502")],
            )
            self.assertTrue(any(s.get("finding") == "third-item" and s["reason"] == "max_per_run=2" for s in payload["skipped"]))

            updated_raw = tsv.read_bytes().decode("utf-8")
            expected = "".join([
                "date\tfinding\tevidence\tcount\tfix_ticket\tstatus\r\n",
                "\n",
                "2026-12-18\tthird-item\tPR #30\t2\t-\topen\textra-col\n",
                "2026-12-19\ttop-item\tPR #10, PR #11\t5\t#501\topen\textra-keep\r\n",
                "bad-row-only-one-col\n",
                "2026-12-19\tsecond-item\tPR #20\t3\t#502\topen\n",
                "2026-12-19\tsingle-hit\tPR #99\t1\t-\topen\n",
            ])
            self.assertEqual(updated_raw, expected)

            gh_data = json.loads(gh_state.read_text(encoding="utf-8"))
            self.assertEqual(len(gh_data["created"]), 2)

            # Re-running immediately hits 24h cap for third-item and skips already-linked rows.
            proc2 = _run_cli(
                "--promote-observations",
                "--apply",
                "--tsv", str(tsv),
                "--state-file", str(state),
                "--gh-bin", str(gh_bin),
                "--now", self.NOW,
                "--json",
            )
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            payload2 = json.loads(proc2.stdout)
            self.assertEqual(payload2["promoted"], [])
            self.assertTrue(
                any(s.get("finding") == "third-item" and s["reason"].startswith("rate_cap_24h=2/2") for s in payload2["skipped"])
            )
            self.assertEqual(len(json.loads(gh_state.read_text(encoding="utf-8"))["created"]), 2)

    def test_apply_respects_dedup_cooldown_and_7d_cap(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            tsv = tmp / "team-observations.tsv"
            state = tmp / "auto-file.json"
            tsv.write_text("\n".join([
                "2026-12-20\talready-open\tPR #1\t4\t-\topen",
                "2026-12-20\tin-cooldown\tPR #2\t4\t-\topen",
                "2026-12-20\tcap-blocked\tPR #3\t3\t-\topen",
            ]) + "\n", encoding="utf-8")

            state.write_text(json.dumps({
                "filed_events": [
                    {"ts": "2026-12-14T12:00:00Z", "fp": "ci-perf:a", "issue": 1, "title": "a"},
                    {"ts": "2026-12-15T12:00:00Z", "fp": "ci-perf:b", "issue": 2, "title": "b"},
                    {"ts": "2026-12-16T12:00:00Z", "fp": "ci-perf:c", "issue": 3, "title": "c"},
                    {"ts": "2026-12-17T12:00:00Z", "fp": "ci-perf:d", "issue": 4, "title": "d"},
                    {"ts": "2026-12-18T12:00:00Z", "fp": "ci-perf:e", "issue": 5, "title": "e"},
                ],
                "fingerprints": {},
            }), encoding="utf-8")

            gh_bin, gh_state = _init_fake_gh(
                tmp,
                issues=[
                    {
                        "number": 77,
                        "title": "team-audit: observation already-open",
                        "state": "OPEN",
                        "closedAt": None,
                    },
                    {
                        "number": 78,
                        "title": "team-audit: observation in-cooldown",
                        "state": "CLOSED",
                        "closedAt": "2026-12-20T06:00:00Z",
                    },
                ],
            )
            before = tsv.read_text(encoding="utf-8")
            proc = _run_cli(
                "--promote-observations",
                "--apply",
                "--tsv", str(tsv),
                "--state-file", str(state),
                "--gh-bin", str(gh_bin),
                "--now", self.NOW,
                "--json",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)
            self.assertEqual(payload["promoted"], [])
            reasons = {s["finding"]: s["reason"] for s in payload["skipped"]}
            self.assertEqual(reasons["already-open"], "dedup_open=#77")
            self.assertTrue(reasons["in-cooldown"].startswith("cooldown_until_24h_after="))
            self.assertEqual(reasons["cap-blocked"], "rate_cap_7d=5/5")
            self.assertEqual(tsv.read_text(encoding="utf-8"), before)
            self.assertEqual(json.loads(gh_state.read_text(encoding="utf-8"))["created"], [])

    def test_apply_trips_two_strike_circuit_breaker_without_ready_for_agent(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            tsv = tmp / "team-observations.tsv"
            state = tmp / "auto-file.json"
            tsv.write_text("2026-12-20\tflaky-gate\tPR #9\t4\t-\topen\n", encoding="utf-8")
            state.write_text(json.dumps({
                "filed_events": [],
                "fingerprints": {
                    "observation:flaky-gate": {
                        "open_issue": None,
                        "closed_at": "2026-12-18T00:00:00Z",
                        "strikes": ["2026-12-10T00:00:00Z", "2026-12-15T00:00:00Z"],
                        "circuit_broken": False,
                        "escalation_issue": None,
                        "last_title": "team-audit: observation flaky-gate",
                    }
                },
            }), encoding="utf-8")
            gh_bin, gh_state = _init_fake_gh(tmp, next_number=801)
            before = tsv.read_text(encoding="utf-8")

            proc = _run_cli(
                "--promote-observations",
                "--apply",
                "--tsv", str(tsv),
                "--state-file", str(state),
                "--gh-bin", str(gh_bin),
                "--now", self.NOW,
                "--json",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)
            self.assertEqual(payload["promoted"], [])
            self.assertEqual(len(payload["escalated"]), 1)
            self.assertEqual(payload["escalated"][0]["issue_number"], 801)
            self.assertEqual(payload["escalated"][0]["labels"], ["owner", "P1", "role:ops", "size:S"])
            self.assertNotIn("needs-elon", payload["escalated"][0]["labels"])
            self.assertNotIn("ready-for-agent", payload["escalated"][0]["labels"])
            self.assertEqual(tsv.read_text(encoding="utf-8"), before)

            saved_state = json.loads(state.read_text(encoding="utf-8"))
            self.assertTrue(saved_state["fingerprints"]["observation:flaky-gate"]["circuit_broken"])
            gh_created = json.loads(gh_state.read_text(encoding="utf-8"))["created"]
            self.assertEqual(len(gh_created), 1)
            self.assertEqual(gh_created[0]["labels"], ["owner", "P1", "role:ops", "size:S"])

            # A later run while the escalation is open does not file a second issue.
            proc2 = _run_cli(
                "--promote-observations",
                "--apply",
                "--tsv", str(tsv),
                "--state-file", str(state),
                "--gh-bin", str(gh_bin),
                "--now", self.NOW,
                "--json",
            )
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            payload2 = json.loads(proc2.stdout)
            self.assertEqual(payload2["promoted"], [])
            self.assertEqual(payload2["escalated"], [])
            self.assertTrue(
                any(s.get("fp") == "observation:flaky-gate" and s["reason"] == "circuit_breaker_open=#801" for s in payload2["skipped"])
            )
            self.assertEqual(len(json.loads(gh_state.read_text(encoding="utf-8"))["created"]), 1)

    def test_apply_escalation_gh_create_failure_reports_error_and_exits_one(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            tsv = tmp / "team-observations.tsv"
            state = tmp / "auto-file.json"
            tsv.write_text("2026-12-20\tflaky-gate\tPR #9\t4\t-\topen\n", encoding="utf-8")
            state.write_text(json.dumps({
                "filed_events": [],
                "fingerprints": {
                    "observation:flaky-gate": {
                        "open_issue": None,
                        "closed_at": "2026-12-18T00:00:00Z",
                        "strikes": ["2026-12-10T00:00:00Z", "2026-12-15T00:00:00Z"],
                        "circuit_broken": False,
                        "escalation_issue": None,
                        "last_title": "team-audit: observation flaky-gate",
                    }
                },
            }), encoding="utf-8")
            gh_bin, gh_state = _init_fake_gh(
                tmp,
                next_number=801,
                fail_create_titles=["team-audit escalate: observation flaky-gate"],
            )

            proc = _run_cli(
                "--promote-observations",
                "--apply",
                "--tsv", str(tsv),
                "--state-file", str(state),
                "--gh-bin", str(gh_bin),
                "--now", self.NOW,
                "--json",
            )
            self.assertEqual(proc.returncode, 1)
            payload = json.loads(proc.stdout)
            self.assertEqual(payload["escalated"], [])
            self.assertEqual(len(payload["errors"]), 1)
            self.assertEqual(payload["errors"][0]["fp"], "observation:flaky-gate")
            self.assertEqual(payload["errors"][0]["error"], "escalation create: simulated gh create failure")
            self.assertEqual(json.loads(gh_state.read_text(encoding="utf-8"))["created"], [])
            saved_fp = json.loads(state.read_text(encoding="utf-8"))["fingerprints"]["observation:flaky-gate"]
            self.assertIsNone(saved_fp["escalation_issue"])
            self.assertEqual(len(saved_fp["strikes"]), 2)

    def test_apply_partial_gh_failure_preserves_created_link_and_exits_one(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            tsv = tmp / "team-observations.tsv"
            state = tmp / "auto-file.json"
            tsv.write_text("\n".join([
                "2026-12-20\twins-first\tPR #1\t5\t-\topen",
                "2026-12-20\tfails-second\tPR #2\t4\t-\topen",
            ]) + "\n", encoding="utf-8")
            gh_bin, _ = _init_fake_gh(
                tmp,
                next_number=901,
                fail_create_titles=["team-audit: observation fails-second"],
            )
            proc = _run_cli(
                "--promote-observations",
                "--apply",
                "--tsv", str(tsv),
                "--state-file", str(state),
                "--gh-bin", str(gh_bin),
                "--now", self.NOW,
                "--json",
            )
            self.assertEqual(proc.returncode, 1)
            payload = json.loads(proc.stdout)
            self.assertEqual(len(payload["promoted"]), 1)
            self.assertEqual(len(payload["errors"]), 1)
            rows = tsv.read_text(encoding="utf-8").splitlines()
            self.assertEqual(rows[0].split("\t")[4], "#901")
            self.assertEqual(rows[1].split("\t")[4], "-")


class TestScanHotspots(unittest.TestCase):
    def _init_git_repo(self, repo: pathlib.Path) -> None:
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.com"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test User"], check=True)

    def test_git_repo_detects_giant_files_and_test_outliers_capped_at_two_digest_only(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            repo = tmp / "repo"
            repo.mkdir()
            self._init_git_repo(repo)

            # Valid candidates
            _write_lines(repo / "src" / "exact_600.py", 600)          # boundary: NOT > 600
            _write_lines(repo / "src" / "medium_700.py", 700)         # ratio 1.17 (P2)
            _write_lines(repo / "src" / "huge_1300.py", 1300)         # ratio 2.17 (P1)
            _write_lines(repo / "bin" / "giant_script", 650, "echo hi")
            (repo / "bin" / "giant_script").write_text(
                "#!/usr/bin/env bash\n" + (repo / "bin" / "giant_script").read_text(encoding="utf-8"),
                encoding="utf-8",
            )

            # Excluded files that must be ignored even though > 600 lines
            _write_lines(repo / "node_modules" / "pkg" / "index.js", 2000)
            _write_lines(repo / "vendor" / "lib.php", 2000)
            _write_lines(repo / "dist" / "bundle.js", 2000)
            _write_lines(repo / "generated" / "schema.ts", 2000)
            _write_lines(repo / "_outdated" / "old.sh", 2000)
            _write_lines(repo / "src" / "app.min.js", 2000)
            _write_lines(repo / "src" / "types.generated.ts", 2000)
            _write_lines(repo / "src" / "proto.pb.go", 2000)
            _write_lines(repo / "package-lock.json", 2000)
            _write_lines(repo / "docs" / "guide.md", 2000)
            (repo / "src" / "binary.py").write_bytes(b"a\x00b\n" * 800)

            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)

            # Untracked giant file must be ignored by git ls-files scan
            _write_lines(repo / "src" / "untracked_huge.py", 5000)

            timings = tmp / "timings.json"
            timings.write_text(json.dumps({
                "tests": [
                    {"name": "tests/slow_critical.test.sh", "duration_s": 240.0},  # ratio 2.67 (P1)
                    {"name": "tests/slow_minor.test.sh", "duration_s": 110.0},     # ratio 1.22 (P2)
                    {"name": "tests/fast.test.sh", "duration_s": 5.0},
                    {"name": "bad-entry-missing-duration"},
                ]
            }), encoding="utf-8")

            proc = _run_cli(
                "--scan-hotspots",
                "--repo-root", str(repo),
                "--test-timings", str(timings),
                "--json",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)

            self.assertEqual(payload["scan_source"], "git_ls_files")
            self.assertEqual(payload["disposition"], "digest_only")
            self.assertEqual(payload["max_items"], 2)
            # 3 giant files (medium_700, huge_1300, giant_script) + 2 test outliers
            self.assertEqual(payload["total_candidates"], 5)
            self.assertEqual(len(payload["findings"]), 2)
            self.assertEqual(len(payload["warnings"]), 1)

            # Highest impact first: slow_critical (P1, 2.67x) then huge_1300.py (P1, 2.17x)
            first, second = payload["findings"]
            self.assertEqual(first["kind"], "test_outlier")
            self.assertEqual(first["target"], "tests/slow_critical.test.sh")
            self.assertEqual(second["kind"], "giant_file")
            self.assertEqual(second["target"], "src/huge_1300.py")
            for item in payload["findings"]:
                self.assertEqual(item["disposition"], "digest_only")
                self.assertTrue(item["digest_only"])
                self.assertFalse(item["auto_file"])

            # Verify text output marks every item digest_only.
            txt = _run_cli(
                "--scan-hotspots",
                "--repo-root", str(repo),
                "--test-timings", str(timings),
            )
            self.assertEqual(txt.returncode, 0, txt.stderr)
            digest_lines = [line for line in txt.stdout.splitlines() if line.startswith("AUTO-FILE DIGEST-ONLY ")]
            self.assertEqual(len(digest_lines), 2)
            self.assertTrue(all("[digest_only]" in line for line in digest_lines))

    def test_walk_fallback_and_dict_timings_format(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            repo = tmp / "plain"
            repo.mkdir()
            _write_lines(repo / "app.py", 601)
            _write_lines(repo / "vendor" / "ignored.py", 900)
            timings = tmp / "timings-dict.json"
            timings.write_text(json.dumps({"suite/a.py": 95.5, "suite/b.py": 12.0}), encoding="utf-8")

            proc = _run_cli(
                "--scan-hotspots",
                "--repo-root", str(repo),
                "--test-timings", str(timings),
                "--json",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)
            self.assertEqual(payload["scan_source"], "walk")
            self.assertEqual(len(payload["findings"]), 2)
            self.assertEqual({f["target"] for f in payload["findings"]}, {"app.py", "suite/a.py"})


class TestCliValidation(unittest.TestCase):
    def test_usage_and_error_exit_codes(self) -> None:
        self.assertEqual(_run_cli().returncode, 2)
        self.assertEqual(_run_cli("--promote-observations", "--scan-hotspots").returncode, 2)
        self.assertEqual(_run_cli("--scan-hotspots").returncode, 2)

        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            self.assertEqual(_run_cli("--promote-observations", "--tsv", str(tmp / "missing.tsv")).returncode, 2)

            bad_json = tmp / "bad.json"
            bad_json.write_text("{not-json", encoding="utf-8")
            tsv = tmp / "obs.tsv"
            tsv.write_text("", encoding="utf-8")
            self.assertEqual(
                _run_cli("--promote-observations", "--tsv", str(tsv), "--state-file", str(bad_json)).returncode,
                2,
            )
            self.assertEqual(
                _run_cli("--promote-observations", "--tsv", str(tsv), "--now", "not-a-date").returncode,
                2,
            )
            self.assertEqual(
                _run_cli("--scan-hotspots", "--repo-root", str(tmp), "--test-timings", str(bad_json)).returncode,
                2,
            )


if __name__ == "__main__":
    unittest.main()
