#!/usr/bin/env python3
"""Unit tests for script/lib/health-alert.py (#3081)."""
import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest

LIB_PATH = os.path.join(os.path.dirname(__file__), "..", "lib", "health-alert.py")
_spec = importlib.util.spec_from_file_location("health_alert", LIB_PATH)
ha = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ha)


def _write_exec(path, content):
    with open(path, "w", encoding="utf-8") as f:
        f.write(content)
    os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)


class HealthAlertTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.state_path = os.path.join(self.dir, "state.json")
        self.alerts_log = os.path.join(self.dir, "alerts.jsonl")
        self.alert_bin = os.path.join(self.dir, "alert.sh")
        self.gh_log = os.path.join(self.dir, "gh.log")
        self.gh_issues = os.path.join(self.dir, "issues.json")
        self.gh_bin = os.path.join(self.dir, "gh.sh")

        with open(self.gh_issues, "w", encoding="utf-8") as f:
            json.dump([], f)

        _write_exec(
            self.alert_bin,
            "#!/usr/bin/env bash\n"
            f'if [ -f "{self.dir}/alert.fail" ]; then echo "bearer PLANTEDSECRET" >&2; exit 1; fi\n'
            f'cat >> "{self.alerts_log}"\n',
        )
        _write_exec(
            self.gh_bin,
            "#!/usr/bin/env bash\n"
            f'printf "%s\\n" "$*" >> "{self.gh_log}"\n'
            'case "$1 $2" in\n'
            f'  "issue list") cat "{self.gh_issues}" ;;\n'
            '  "issue create")\n'
            f'    [ ! -f "{self.dir}/gh.fail" ] || exit 1\n'
            '    body=""; shift 2\n'
            '    while [ $# -gt 0 ]; do [ "$1" = "--body" ] && { body="$2"; shift 2; } || shift; done\n'
            f'    python3 -c \'import json,sys; p,b=sys.argv[1],sys.argv[2]; r=json.load(open(p)); n=len(r)+1; r.append({{"number":n,"body":b}}); json.dump(r,open(p,"w")); print(f"https://github.com/example/ops/issues/{{n}}")\' "{self.gh_issues}" "$body"\n'
            '    ;;\n'
            '  "issue close")\n'
            f'    [ ! -f "{self.dir}/gh.close.fail" ] || exit 1\n'
            f'    python3 -c \'import json,sys; p,n=sys.argv[1],int(sys.argv[2]); r=[x for x in json.load(open(p)) if x["number"]!=n]; json.dump(r,open(p,"w"))\' "{self.gh_issues}" "$3"\n'
            '    ;;\n'
            'esac\n',
        )

    def tearDown(self):
        self.tmp.cleanup()

    def _fault(self, host="alpha", kind="ssh", target="alpha", code="unreachable", level="P0", heal_class="escalate", detail="down"):
        return {
            "host": host,
            "kind": kind,
            "target": target,
            "code": code,
            "level": level,
            "heal_class": heal_class,
            "detail": detail,
            "fingerprint": ha.fingerprint(host, kind, target, code),
        }

    def _read_alerts(self):
        if not os.path.isfile(self.alerts_log):
            return []
        with open(self.alerts_log, encoding="utf-8") as f:
            return [json.loads(line) for line in f if line.strip()]

    def test_clean_redacts_secrets_and_preserves_service_name(self):
        self.assertNotIn("secretvalue", ha.clean("token=secretvalue bearer abc123"))
        self.assertEqual(ha.clean("mailbox-send-token: Keychain item missing"), "mailbox-send-token: Keychain item missing")
        self.assertNotIn(" — ", ha.clean("one — two"))

    def test_state_round_trip_preserves_extra_keys(self):
        state = {"schema": 1, "active": {}, "heal_attempts": {}, "ssh_strikes": {"alpha": 1}}
        ha.save_state(self.state_path, state)
        loaded = ha.load_state(self.state_path)
        self.assertEqual(loaded["ssh_strikes"], {"alpha": 1})

    def test_corrupt_state_starts_fresh(self):
        with open(self.state_path, "w", encoding="utf-8") as f:
            f.write("{broken json")
        loaded = ha.load_state(self.state_path, label="test")
        self.assertEqual(loaded, {"schema": 1, "active": {}, "heal_attempts": {}})

    def test_alert_dedupe_recovery_and_partial_gh_retry(self):
        state = ha.load_state(self.state_path)
        cfg = {"command": [self.alert_bin], "github_repo": "example/ops", "github_labels": ["P0", "fleet-health"], "issue_title_prefix": "[fleet-health]"}
        f1 = self._fault()

        # First run: push succeeds, gh create fails.
        open(os.path.join(self.dir, "gh.fail"), "w").close()
        sent, rec = ha.process_alerts("alpha", [f1], state, cfg, gh_bin=self.gh_bin, marker_prefix="fleet-health-fp")
        self.assertEqual((sent, rec), (1, 0))
        self.assertEqual(len(self._read_alerts()), 1)
        self.assertTrue(state["active"][f1["fingerprint"]]["push_alerted"])
        self.assertIsNone(state["active"][f1["fingerprint"]]["github_issue"])

        # Second run: push is NOT repeated, gh retries and succeeds.
        os.unlink(os.path.join(self.dir, "gh.fail"))
        sent, rec = ha.process_alerts("alpha", [f1], state, cfg, gh_bin=self.gh_bin, marker_prefix="fleet-health-fp")
        self.assertEqual((sent, rec), (1, 0))
        self.assertEqual(len(self._read_alerts()), 1)
        self.assertEqual(state["active"][f1["fingerprint"]]["github_issue"], 1)

        # Third run: fault persists, zero alerts sent.
        sent, rec = ha.process_alerts("alpha", [f1], state, cfg, gh_bin=self.gh_bin, marker_prefix="fleet-health-fp")
        self.assertEqual((sent, rec), (0, 0))

        # Fourth run: fault clears, 1 recovery push and issue close.
        sent, rec = ha.process_alerts("alpha", [], state, cfg, gh_bin=self.gh_bin, marker_prefix="fleet-health-fp")
        self.assertEqual((sent, rec), (0, 1))
        events = [a["event"] for a in self._read_alerts()]
        self.assertEqual(events, ["alert", "recovery"])
        self.assertEqual(state["active"], {})

    def test_scope_filter_preserves_other_tier_active_faults(self):
        state = ha.load_state(self.state_path)
        cfg = {"command": [self.alert_bin]}
        fast_fault = self._fault(host="alpha", kind="ssh", target="alpha", code="unreachable")
        med_fault = self._fault(host="alpha", kind="runners", target="alpha", code="runners", level="P1")

        ha.process_alerts("alpha", [fast_fault], state, cfg)
        ha.process_alerts(
            "alpha",
            [med_fault],
            state,
            cfg,
            scope_filter=lambda prev: prev.get("kind") == "runners",
        )
        self.assertIn(fast_fault["fingerprint"], state["active"])
        self.assertIn(med_fault["fingerprint"], state["active"])
        self.assertEqual([a["event"] for a in self._read_alerts()], ["alert", "alert"])

    def test_heal_attempts_cli_round_trip(self):
        fp = subprocess.check_output(
            [sys.executable, LIB_PATH, "fingerprint", "alpha", "fleet", "claude", "mismatch"],
            text=True,
        ).strip()
        self.assertEqual(fp, ha.fingerprint("alpha", "fleet", "claude", "mismatch"))

        rc = subprocess.call([sys.executable, LIB_PATH, "check-attempt", "--state", self.state_path, "--fp", fp])
        self.assertEqual(rc, 0)

        subprocess.check_call([
            sys.executable, LIB_PATH, "record-attempt",
            "--state", self.state_path, "--fp", fp, "--host", "alpha",
            "--kind", "claude", "--target", "claude", "--code", "mismatch",
            "--action", "select", "--status", "failed", "--detail", "nope", "--now", "1766800000",
        ])
        proc = subprocess.run(
            [sys.executable, LIB_PATH, "check-attempt", "--state", self.state_path, "--fp", fp],
            text=True,
            capture_output=True,
        )
        self.assertEqual(proc.returncode, 1)
        self.assertTrue(proc.stdout.strip())

        subprocess.check_call([sys.executable, LIB_PATH, "clear-attempts", "--state", self.state_path, "--fp", fp])
        rc = subprocess.call([sys.executable, LIB_PATH, "check-attempt", "--state", self.state_path, "--fp", fp])
        self.assertEqual(rc, 0)

    def test_prune_cleared_attempts_respects_scope_filter(self):
        attempts = {
            "fp1": {"host": "alpha", "kind": "disk", "status": "failed"},
            "fp2": {"host": "alpha", "kind": "runners", "status": "failed"},
        }
        removed = ha.prune_cleared_attempts(attempts, set(), scope_filter=lambda e: e.get("kind") == "disk")
        self.assertEqual(removed, ["fp1"])
        self.assertNotIn("fp1", attempts)
        self.assertIn("fp2", attempts)

    def test_concurrent_claim_attempt_allows_exactly_one_winner(self):
        fp = ha.fingerprint("alpha", "fleet", "toolchain", "node_pin")
        procs = [
            subprocess.Popen(
                [
                    sys.executable, LIB_PATH, "claim-attempt",
                    "--state", self.state_path, "--fp", fp, "--host", "alpha",
                    "--kind", "toolchain", "--target", "toolchain", "--code", "node_pin",
                    "--action", "asdf install", "--detail", "claimed",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            for _ in range(6)
        ]
        codes = [p.wait(timeout=10) for p in procs]
        for p in procs:
            p.stdout.close()
            p.stderr.close()
        self.assertEqual(codes.count(0), 1, codes)
        self.assertEqual(codes.count(1), 5, codes)
        state = ha.load_state(self.state_path)
        self.assertEqual(state["heal_attempts"][fp]["status"], "in_progress")

    def test_state_lock_serializes_updates_without_losing_keys(self):
        ha.save_state(self.state_path, {"schema": 1, "active": {}, "heal_attempts": {}})
        worker = (
            "import importlib.util, sys\n"
            f"spec = importlib.util.spec_from_file_location('ha', {LIB_PATH!r})\n"
            "ha = importlib.util.module_from_spec(spec); spec.loader.exec_module(ha)\n"
            "k = sys.argv[2]\n"
            "with ha.state_lock(sys.argv[1]):\n"
            "    s = ha.load_state(sys.argv[1])\n"
            "    s['active'][k] = {'ok': True}\n"
            "    ha.save_state(sys.argv[1], s)\n"
        )
        procs = [subprocess.Popen([sys.executable, "-c", worker, self.state_path, f"fp_{i}"]) for i in range(6)]
        for p in procs:
            self.assertEqual(p.wait(timeout=10), 0)
        state = ha.load_state(self.state_path)
        self.assertEqual(set(state["active"]), {f"fp_{i}" for i in range(6)})


if __name__ == "__main__":
    unittest.main()
