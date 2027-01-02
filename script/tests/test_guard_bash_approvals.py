"""#2619: guard-bash.py reads one approval or an `approvals` list, and apply scripts take `<component> <sha>`.

Run: python3 -m unittest script/tests/test_guard_bash_approvals.py
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
HOOK = os.path.join(ROOT, "templates", "agent-team", ".claude", "hooks", "guard-bash.py")
SHA = "0123456789abcdef0123456789abcdef01234567"
OTHER = "89abcdef0123456789abcdef0123456789abcdef"
COMPONENTS = {"production_branches": {"web/production": "web", "player/production": "player"},
              "production_hosts": ["prod.example.invalid"], "schema_override": "SCHEMA_APPROVED"}
SINGLE_APP = {"production_branches": ["production"], "promote_scripts": ["promote-production.sh"]}
DEPLOY = f"op/bin/deploy-stage.sh production web {SHA}"
SECRET = f"op/bin/set-production-secret.sh web {SHA} SOME_KEY"
SQL = f"op/bin/apply-production-sql.sh web {SHA} --dry-run db x.sql"
STEP = f"op/bin/run-production-data-step.sh web {SHA} backfill-slugs"
SSH = "ssh root@prod.example.invalid 'systemctl restart app'"


def entry(**fields):
    now = int(time.time())
    return {"scope": "promote", "component": "web", "target": SHA, "schema": True, "apply": True,
            "created_at": now, "expires_at": now + 1800, **fields}


def host(**fields):
    now = int(time.time())
    return {"scope": "host", "target": None, "schema": False, "apply": False,
            "created_at": now, "expires_at": now + 8 * 3600, **fields}


class ApprovalCase(unittest.TestCase):
    config = COMPONENTS

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = os.path.realpath(tmp.name)
        self.approval = os.path.join(self.home, "approval.json")
        self.env = {**os.environ, "HOME": self.home, "GUARD_APPROVAL_FILE": self.approval,
                    "GUARD_APPROVAL_ROOT": os.path.join(self.home, "none"),
                    "GUARD_CONFIG": os.path.join(self.home, "guard-config.json")}
        with open(self.env["GUARD_CONFIG"], "w") as fh:
            json.dump(self.config, fh)

    def write(self, data, path=None):
        path = path or self.approval
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as fh:
            json.dump(data, fh)

    def approve(self, *entries):
        self.write({"approvals": list(entries)})

    def reason(self, command):
        """The deny reason, or None when the command is allowed."""
        payload = json.dumps({"tool_name": "Bash", "cwd": self.home, "tool_input": {"command": command}})
        run = subprocess.run([sys.executable, HOOK], input=payload, capture_output=True, text=True, env=self.env)
        self.assertEqual(run.returncode, 0, run.stderr)
        if not run.stdout.strip():
            return None
        out = json.loads(run.stdout)["hookSpecificOutput"]
        self.assertEqual(out["permissionDecision"], "deny")
        return out["permissionDecisionReason"]

    def allowed(self, *commands):
        for command in commands:
            with self.subTest(command=command):
                self.assertIsNone(self.reason(command))

    def denied(self, command, needle):
        reason = self.reason(command)
        self.assertIsNotNone(reason, f"expected deny: {command}")
        self.assertIn(needle, reason)


class ListFile(ApprovalCase):
    def test_one_live_entry_covers_its_commands(self):
        self.approve(entry())
        self.allowed(DEPLOY, f"SCHEMA_APPROVED=1 {DEPLOY}", SECRET, SQL, STEP, f"git push origin {SHA}:web/production")

    def test_host_and_promote_entries_coexist_in_any_order(self):
        for entries in ((host(), entry()), (entry(), host())):
            self.approve(*entries)
            self.allowed(SSH, DEPLOY, SECRET)

    def test_later_schema_entry_for_the_same_sha_counts(self):
        self.approve(entry(schema=False, apply=False), entry())
        self.allowed(SECRET, f"SCHEMA_APPROVED=1 {DEPLOY}")

    def test_dead_entries_do_not_hide_a_live_one(self):
        now = int(time.time())
        self.approve(entry(expires_at=now - 10), entry(expires_at=None), "junk", entry())
        self.allowed(SECRET, DEPLOY)

    def test_fields_of_two_entries_never_combine(self):
        self.approve(entry(schema=False, apply=False), entry(target=OTHER), entry(component="player"),
                     entry(schema=True, apply=False), entry(schema=False, apply=True))
        self.denied(SECRET, "does not cover")
        self.approve(entry(schema=False, apply=False), entry(target=OTHER))
        self.denied(f"SCHEMA_APPROVED=1 {DEPLOY}", "does not cover the schema")

    def test_dead_or_badly_dated_entries_are_denied(self):
        now = int(time.time())
        cases = (({"expires_at": now - 10}, "expired"), ({"expires_at": now + 7200}, "longer window"),
                 ({"expires_at": float("inf")}, "longer window"), ({"expires_at": None}, "no expiry"),
                 ({"expires_at": str(now + 60)}, "no expiry"), ({"expires_at": float("nan")}, "no expiry"),
                 ({"expires_at": True}, "no expiry"))
        for fields, needle in cases:
            self.approve(entry(**fields), entry(**fields))
            for command in (SECRET, DEPLOY):
                with self.subTest(fields=fields, command=command):
                    self.denied(command, needle)
        no_expiry = entry()
        del no_expiry["expires_at"]
        self.approve(no_expiry)
        self.denied(SECRET, "no expiry")

    def test_host_window_bound(self):
        self.approve(host(expires_at=int(time.time()) + 337 * 3600))
        self.denied(SSH, "longer window")

    def test_wrong_scope_target_component_or_flags_are_denied(self):
        cases = (({"scope": "rollback"}, f"is for `rollback {SHA}`"), ({"target": OTHER}, "not this target"),
                 ({"component": "player"}, "component `player`, not `web`"), ({"component": ""}, "not `web`"),
                 ({"schema": False}, "does not cover the schema"), ({"apply": False}, "does not cover the apply"),
                 ({"schema": 1}, "does not cover the schema"), ({"apply": "true"}, "does not cover the apply"))
        for fields, needle in cases:
            self.approve(entry(**fields))
            for command in (SECRET, SQL, STEP):
                with self.subTest(fields=fields, command=command):
                    self.denied(command, needle)

    def test_the_nearest_entry_gives_the_reason(self):
        self.approve(entry(schema=False, apply=False), host())
        self.denied(SECRET, "does not cover the schema and apply")

    def test_malformed_files_and_entries_are_denied(self):
        """The hook lets a command through when a check raises, so each shape must end in a deny."""
        for data in ({"approvals": []}, {"approvals": None}, {"approvals": entry()}, {"approvals": "x"},
                     {**entry(), "approvals": []}, [], [entry()], None, 5, {"approvals": [None, 5, "x", [entry()]]},
                     {"approvals": [entry(scope=["promote"])]}, {"approvals": [entry(scope={"a": 1})]},
                     {"approvals": [entry(scope=None)]}, {"approvals": [entry(target=5)]},
                     {"approvals": [entry(target=[SHA])]}, {"approvals": [entry(component=["web"])]},
                     entry(scope=["promote"]), entry(target=5)):
            self.write(data)
            for command in (SECRET, DEPLOY, f"SCHEMA_APPROVED=1 {DEPLOY}"):
                with self.subTest(data=data, command=command):
                    self.denied(command, "needs the owner's go")
        self.approve(entry(scope=["host"]), entry(target=5))
        self.denied(SSH, "needs the owner's go")


class Component(ApprovalCase):
    def test_deploy_and_push_must_match_the_component(self):
        for data in (entry(component="player"), {"approvals": [entry(component="player")]}):
            self.write(data)
            for command in (DEPLOY, f"SCHEMA_APPROVED=1 {DEPLOY}", f"git push origin {SHA}:web/production"):
                with self.subTest(data=data, command=command):
                    self.denied(command, "component `player`, not `web`")
            self.allowed(f"op/bin/deploy-stage.sh production player {SHA}")

    def test_null_component_covers_any_component(self):
        self.approve(entry(component=None))
        self.allowed(DEPLOY, SECRET, SQL, STEP)

    def test_a_command_naming_no_component_is_not_compared(self):
        self.approve(entry())
        self.allowed(f"op/bin/deploy-stage.sh production {SHA}", f"op/bin/set-production-secret.sh {SHA} SOME_KEY")

    def test_unknown_component_is_denied(self):
        self.approve(entry(component=None), entry(component="nope"))
        self.denied(f"op/bin/set-production-secret.sh nope {SHA} SOME_KEY", "literal 40 character release sha")

    def test_component_form_needs_the_literal_sha(self):
        self.approve(entry())
        for rest in ("$SHA KEY", SHA[:12] + " KEY", "", "KEY " + SHA):
            with self.subTest(rest=rest):
                self.denied(f"op/bin/set-production-secret.sh web {rest}", "literal 40 character release sha")

    def test_data_step_arguments_stay_exact(self):
        self.approve(entry())
        self.denied(f"{STEP} --accept-data-loss", "takes only")
        self.denied(f"op/bin/run-production-data-step.sh web {SHA}", "takes only")

    def test_the_owner_command_names_the_component(self):
        self.denied(SECRET, f"promote web {SHA} --schema --apply")
        self.denied(DEPLOY, f"promote web {SHA}")


class SingleObjectFile(ApprovalCase):
    config = SINGLE_APP

    def single(self, **fields):
        data = entry(**fields)
        del data["component"]
        self.write(data)

    def test_sha_first_commands(self):
        self.single()
        self.allowed(f"bin/promote-production.sh {SHA}", f"SCHEMA_APPROVED=1 bin/promote-production.sh {SHA}",
                     f"bin/set-production-secret.sh {SHA} SOME_KEY", f"bin/apply-production-sql.sh {SHA} x.sql",
                     f"bin/run-production-data-step.sh {SHA} backfill-slugs", f"git push origin {SHA}:production")

    def test_denials(self):
        command = f"bin/set-production-secret.sh {SHA} SOME_KEY"
        self.denied(command, "no owner approval is on file")
        for fields, needle in (({"schema": False}, "the schema"), ({"apply": False}, "the apply"),
                               ({"target": OTHER}, "not this target"), ({"scope": "rollback"}, "is for `rollback"),
                               ({"expires_at": int(time.time()) - 5}, "expired")):
            with self.subTest(fields=fields):
                self.single(**fields)
                self.denied(command, needle)

    def test_component_form_is_off_without_configured_components(self):
        self.write(entry())
        self.denied(SECRET, "literal 40 character release sha")


class SeveralFiles(ApprovalCase):
    def test_a_live_file_hides_the_files_after_it(self):
        """Another project's approval never adds to the project's own live one."""
        del self.env["GUARD_APPROVAL_FILE"]
        with open(self.env["GUARD_CONFIG"], "w") as fh:
            json.dump({**COMPONENTS, "approval_namespace": "acme"}, fh)
        self.write({"approvals": [entry()]}, os.path.join(self.home, ".config", "acme", "approval.json"))
        self.write({"approvals": [host()]}, os.path.join(self.home, ".config", "zeta", "approval.json"))
        self.allowed(DEPLOY)
        self.denied(SSH, f"is for `promote {SHA}`")


class ElonApprovePromote(ApprovalCase):
    """#3613: opt-in coordinator-only `owner-approve.sh promote` after explicit owner chat approval."""
    config = {**COMPONENTS, "elon_can_approve_promote": True}

    def setUp(self):
        super().setUp()
        self.env.pop("ORCA_DISPATCH_ID", None)
        self.env.pop("WORKER_ROLE", None)
        self.transcript = None
        self.set_brief("/elon\nOwner approved promote in chat.\n")

    def set_brief(self, text):
        path = os.path.join(self.home, "transcript.jsonl")
        with open(path, "w") as fh:
            fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
        self.transcript = path

    def set_config(self, cfg):
        with open(self.env["GUARD_CONFIG"], "w") as fh:
            json.dump(cfg, fh)

    def reason(self, command):
        payload = {"tool_name": "Bash", "cwd": self.home, "tool_input": {"command": command}}
        if self.transcript:
            payload["transcript_path"] = self.transcript
        run = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), capture_output=True, text=True, env=self.env)
        self.assertEqual(run.returncode, 0, run.stderr)
        if not run.stdout.strip():
            return None
        out = json.loads(run.stdout)["hookSpecificOutput"]
        self.assertEqual(out["permissionDecision"], "deny")
        return out["permissionDecisionReason"]

    def test_coordinator_promote_allowed_when_opted_in(self):
        self.allowed(
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} --schema",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} --schema --apply",
            f"ELON_OWNER_APPROVED=1 op/bin/owner-approve.sh promote web {SHA}",
            f"ELON_OWNER_APPROVED=1 op/bin/owner-approve.sh promote player {SHA} --schema --apply",
            f"bin/owner-approve.sh promote {SHA}",
        )
        self.transcript = None
        self.env["WORKER_ROLE"] = "coordinator"
        self.allowed(f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}")
        self.env["WORKER_ROLE"] = "elon"
        self.allowed(f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}")

    def test_opt_in_must_be_strict_boolean_true(self):
        cmd = f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}"
        for cfg in (
            COMPONENTS,
            {**COMPONENTS, "elon_can_approve_promote": False},
            {**COMPONENTS, "elon_can_approve_promote": 1},
            {**COMPONENTS, "elon_can_approve_promote": "true"},
            {**COMPONENTS, "elon_can_approve_promote": None},
            {**COMPONENTS, "elon_can_approve_promote": [True]},
        ):
            with self.subTest(cfg=cfg.get("elon_can_approve_promote")):
                self.set_config(cfg)
                self.denied(cmd, "is the owner's own approval")
        with open(self.env["GUARD_CONFIG"], "w") as fh:
            fh.write("{not-valid-json")
        self.denied(cmd, "is the owner's own approval")

    def test_workers_and_unidentified_sessions_are_denied(self):
        cmd = f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}"
        self.env["ORCA_DISPATCH_ID"] = "ctx_worker123"
        self.denied(cmd, "is the owner's own approval")
        self.env.pop("ORCA_DISPATCH_ID")

        self.env["WORKER_ROLE"] = "release-manager"
        self.denied(cmd, "is the owner's own approval")
        self.env.pop("WORKER_ROLE")

        for brief in (
            "Worker role: release-manager\nRefs #1\n",
            "Worker role: elon\nRefs #1\n",
            "You are a dispatched worker.\n=== TASK ===\nWorker role: fullstack-dev\n",
            "You are a dispatched worker.\nFollow .claude/agents/elon.md\n",
            "# release-manager - deploy\n\nRole: release-manager\n",
        ):
            with self.subTest(brief=brief):
                self.set_brief(brief)
                self.denied(cmd, "is the owner's own approval")

        self.transcript = None
        self.denied(cmd, "is the owner's own approval")

    def test_non_promote_scopes_and_bad_args_are_denied(self):
        for cmd in (
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh rollback {SHA}",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh host",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh force-push main",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh sysadmin",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh setup-secret",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh merge 2",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh asc-submit",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh play-submit",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh status",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh revoke",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} --apply",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} --schema --schema",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} --schema --apply --apply",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} --ttl 3600",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote HEAD",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA[:12]}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA.upper()}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote nope {SHA}",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote web",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh",
        ):
            with self.subTest(cmd=cmd):
                self.denied(cmd, "is the owner's own approval")

    def test_wrappers_extra_env_pipes_redirects_and_approval_writes_are_denied(self):
        for cmd in (
            f"bash -c 'ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}'",
            f"sh bin/owner-approve.sh promote {SHA}",
            f"python3 bin/owner-approve.sh promote {SHA}",
            f"env ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}",
            f"sudo ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}",
            f"ELON_OWNER_APPROVED=0 bin/owner-approve.sh promote {SHA}",
            f"FOO=1 ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}",
            f"ELON_OWNER_APPROVED=1 HOME=/tmp bin/owner-approve.sh promote {SHA}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} | cat",
            f"echo y | ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} > /tmp/out",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} > /dev/null",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} < /dev/null",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} && echo ok",
            f"cd /tmp && ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}",
            f"cat $(ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA})",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} # owner's ok\nELON_OWNER_APPROVED=1 bin/owner-approve.sh rollback {SHA}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} # owner's ok\nELON_OWNER_APPROVED=1 bin/owner-approve.sh host",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} # comment",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}\nELON_OWNER_APPROVED=1 bin/owner-approve.sh rollback {SHA}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}\rELON_OWNER_APPROVED=1 bin/owner-approve.sh host",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} \\\n--schema",
        ):
            with self.subTest(cmd=cmd):
                self.denied(cmd, "is the owner's own approval")

        for cmd in (
            f"echo '{{}}' > {self.approval}",
            f"cp /tmp/x {self.approval}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA} > {self.approval}",
        ):
            with self.subTest(cmd=cmd):
                self.denied(cmd, "owner's")

    def test_component_arg_requires_configured_components(self):
        self.set_config({**SINGLE_APP, "elon_can_approve_promote": True})
        self.allowed(f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {SHA}")
        self.denied(f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote web {SHA}", "is the owner's own approval")


class CommentLineBypass(ApprovalCase):
    """#3621: a quote or trailing backslash inside a # comment cannot hide an approval or deploy command."""

    def test_comment_apostrophe_or_continuation_cannot_hide_owner_approve(self):
        for cmd in (
            "ls # it's\nbin/owner-approve.sh host",
            "ls # comment \\\nbin/owner-approve.sh host",
            'gh pr comment 5 --body "$(printf "fix #12")"; bin/owner-approve.sh host',
            "echo ${x:- #}; bin/owner-approve.sh host",
            "git commit -m \"$(cat <<'EOF'\nfix: don't break\nEOF\n)\"; bin/owner-approve.sh host",
            "echo \"$(for ((i=0; i < 1 << 2; i++)); do\n echo $i\ndone)\" # it's\nbin/owner-approve.sh host",
            "echo \"$(time -p ((1 << 2\n + 3)))\" # it's\nbin/owner-approve.sh host",
        ):
            with self.subTest(cmd=cmd):
                self.denied(cmd, "is the owner's own approval")

    def test_heredoc_apostrophe_cannot_hide_production_push(self):
        cmd = f"git commit -m \"$(cat <<'EOF'\nfix: don't break\nEOF\n)\" && git push origin {SHA}:web/production"
        self.denied(cmd, "needs the owner's go")


if __name__ == "__main__":
    unittest.main()
