"""Fail-first tests for /no-prose Batch 2 runtime hooks: R1-R9, R20, R21, and session-start.md (#3179).

Run: python3 -m unittest script/tests/test_no_prose_hooks.py
"""
from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
HOOKS_DIR = os.path.join(ROOT, "templates", "agent-team", ".claude", "hooks")
GUARD_BASH = os.path.join(HOOKS_DIR, "guard-bash.py")
WORKER_BUDGET = os.path.join(HOOKS_DIR, "worker-budget.py")
RULE_CHECKS = os.path.join(HOOKS_DIR, "rule-checks.py")
OWNER_STOP = os.path.join(HOOKS_DIR, "owner-decisions-stop.py")
SESSION_START = os.path.join(HOOKS_DIR, "session-start.md")

BRIEF_VALID = (
    "Refs #100\n"
    "## Acceptance\n- [ ] works\n"
    "## Out of scope\nother files\n"
    "## Allowed files\n- src/allowed.ts\n\n"
    "Grill approved: fixture\n\n"
    "## Verify\nbash script/checks-local.sh\n"
    "## Finish\nopen PR and send worker_done\n"
)


class HookTestBase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="no-prose-hooks-")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.home = os.path.join(self.tmp, "home")
        self.bin = os.path.join(self.tmp, "bin")
        self.repo = os.path.join(self.tmp, "repo")
        os.makedirs(self.home)
        os.makedirs(self.bin)
        os.makedirs(self.repo)
        subprocess.run(["git", "init", "-q", "-b", "mingster/issue-3179", self.repo], check=True)
        subprocess.run(["git", "-C", self.repo, "config", "user.email", "dev@example.com"], check=True)
        subprocess.run(["git", "-C", self.repo, "config", "user.name", "Dev"], check=True)
        with open(os.path.join(self.repo, "README.md"), "w", encoding="utf-8") as fh:
            fh.write("init\n")
        subprocess.run(["git", "-C", self.repo, "add", "README.md"], check=True)
        subprocess.run(["git", "-C", self.repo, "commit", "-qm", "init"], check=True)

    def make_transcript(self, content, name="transcript.jsonl", extra_records=None):
        path = os.path.join(self.tmp, name)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": content}}) + "\n")
            for rec in (extra_records or []):
                fh.write(json.dumps(rec) + "\n")
        return path

    def worker_transcript(self, role, extra_brief="", name=None):
        body = (
            "You are working inside Orca, a multi-agent IDE. You are a dispatched worker.\n"
            "orca orchestration send --from term_17aebd38-8f95-4753-9ca7-ebb5a41c6cd2 "
            "--type worker_done --task-id task_1 --dispatch-id ctx_abc123\n"
            "=== TASK ===\n"
            f"Worker role: {role}\n"
            f"{extra_brief}"
        )
        return self.make_transcript(body, name=name or f"worker-{role}.jsonl")

    def coord_transcript(self, name="coord.jsonl"):
        return self.make_transcript(
            "Session role. Otherwise you are the coordinator (`elon`). Follow `.claude/agents/elon.md`.\n/elon watch",
            name=name,
        )

    def write_fake_bin(self, name, script_body):
        path = os.path.join(self.bin, name)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("#!/usr/bin/env bash\n" + script_body + "\n")
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        return path

    def run_guard(self, tool_name, tool_input, cwd=None, transcript=None, extra_env=None):
        payload = {"tool_name": tool_name, "tool_input": tool_input, "cwd": cwd or self.repo}
        if transcript:
            payload["transcript_path"] = transcript
        env = dict(os.environ)
        env["HOME"] = self.home
        env["PATH"] = self.bin + os.pathsep + env.get("PATH", "")
        env["GUARD_APPROVAL_ROOT"] = os.path.join(self.tmp, "no-approval-root")
        for k in ("WORKER_ROLE", "ORCA_DISPATCH_ID", "ORCA_TERMINAL_HANDLE", "RELEASE_MANAGER_MODE"):
            env.pop(k, None)
        if extra_env:
            env.update(extra_env)
        res = subprocess.run(
            [sys.executable, GUARD_BASH],
            input=json.dumps(payload),
            text=True,
            capture_output=True,
            env=env,
            cwd=cwd or self.repo,
            timeout=20,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        if not res.stdout.strip():
            return "allow", ""
        out = json.loads(res.stdout)["hookSpecificOutput"]
        return out.get("permissionDecision", "allow"), out.get("permissionDecisionReason", "")

    def assertGuardDenied(self, tool_name, tool_input, needle="", **kwargs):
        dec, reason = self.run_guard(tool_name, tool_input, **kwargs)
        self.assertEqual(dec, "deny", f"expected deny for {tool_name} {tool_input}, got {dec} ({reason})")
        if needle:
            self.assertIn(needle, reason)
        return reason

    def assertGuardAllowed(self, tool_name, tool_input, **kwargs):
        dec, reason = self.run_guard(tool_name, tool_input, **kwargs)
        self.assertEqual(dec, "allow", f"expected allow for {tool_name} {tool_input}, got {dec}: {reason}")


class TestGuardBashR1ToR9(HookTestBase):
    # R1: refuse direct orca orchestration worker-start (including --no-parent)
    def test_r1_direct_worker_start_denied_and_wrapper_allowed(self):
        self.assertGuardDenied(
            "Bash",
            {"command": 'orca orchestration worker-start --agent claude --worktree new-child --spec "do x"'},
            needle="worker-startup.sh",
        )
        self.assertGuardDenied(
            "Bash",
            {"command": 'orca orchestration worker-start --no-parent --agent claude --spec "do x"'},
            needle="worker-startup.sh",
        )
        brief_path = os.path.join(self.tmp, "brief.md")
        with open(brief_path, "w", encoding="utf-8") as fh:
            fh.write("Refs #100. You are qa-sdet.\n" + BRIEF_VALID)
        self.assertGuardDenied(
            "Bash",
            {"command": f"~/dotfiles/script/worker-startup.sh --no-parent --run r1 --spec {brief_path} --title '#100|qa-sdet'"},
            needle="--no-parent",
        )
        self.assertGuardAllowed(
            "Bash",
            {"command": f"~/dotfiles/script/worker-startup.sh --run r1 --spec {brief_path} --title '#100|qa-sdet' --from term_1 --name qa1"},
        )

    # R2: refuse bare orca orchestration reply, --on to regular workers, invalid --type
    def test_r2_orca_reply_on_and_type_checks(self):
        self.assertGuardDenied(
            "Bash",
            {"command": 'orca orchestration reply --id msg_123 --body "go ahead"'},
            needle="orca-reply.sh",
        )
        self.assertGuardDenied(
            "Bash",
            {"command": 'orca orchestration send --on blueDevil --to term_abc --subject hi --body ok'},
            needle="orca terminal send",
        )
        self.assertGuardDenied(
            "Bash",
            {"command": 'orca orchestration send --to dispatch:ctx_1 --type directive --subject s --body b'},
            needle="directive",
        )
        self.assertGuardAllowed(
            "Bash",
            {"command": '~/dotfiles/script/orca-reply.sh --to term_abc --id msg_123 --body "go ahead"'},
        )
        self.assertGuardAllowed(
            "Bash",
            {"command": 'orca orchestration send --on blueDevil --to bot:sales-agent --type handoff --subject "copy" --body "draft"'},
        )
        self.assertGuardAllowed(
            "Bash",
            {"command": 'orca orchestration send --to dispatch:ctx_1 --type status --subject s --body b'},
        )

    # R3: refuse polling loops calling orca worker-list/check/terminal read
    def test_r3_polling_loops_denied_and_single_calls_allowed(self):
        for cmd in (
            "while true; do orca orchestration worker-list --json; sleep 5; done",
            "while true; do orca orchestration check --terminal term_1; sleep 10; done",
            "sleep 15 && orca terminal read --terminal term_1 --screen",
            "until orca orchestration check --run r1; do sleep 5; done",
            "watch -n 5 orca orchestration worker-list",
        ):
            with self.subTest(cmd=cmd):
                self.assertGuardDenied("Bash", {"command": cmd}, needle="--wait")
        for cmd in (
            "orca orchestration worker-list --json",
            "orca orchestration check --run r1 --wait --types worker_done,escalation --timeout-ms 900000",
            "orca terminal read --terminal term_1 --screen",
            "sleep 2 && echo done",
        ):
            with self.subTest(cmd=cmd):
                self.assertGuardAllowed("Bash", {"command": cmd})

    # R4: bare git push, worker git rebase, git commit --allow-empty, direct gh pr merge, qa-sdet xcodebuild test
    def test_r4_git_push_rebase_empty_merge_and_xcodebuild(self):
        for cmd in ("git push", "git push origin", "git push -u origin"):
            with self.subTest(cmd=cmd):
                self.assertGuardDenied("Bash", {"command": cmd}, needle="HEAD:refs/heads/")
        self.assertGuardAllowed("Bash", {"command": "git push origin HEAD:refs/heads/mingster/issue-3179"})
        self.assertGuardAllowed("Bash", {"command": "git push origin feat/ok"})

        dev_t = self.worker_transcript("fullstack-dev")
        self.assertGuardDenied("Bash", {"command": "git rebase origin/main"}, transcript=dev_t, needle="git merge origin/main")
        self.assertGuardAllowed("Bash", {"command": "git rebase --abort"}, transcript=dev_t)
        self.assertGuardAllowed("Bash", {"command": "git merge origin/main"}, transcript=dev_t)
        self.assertGuardAllowed("Bash", {"command": "git rebase origin/main"})

        self.assertGuardDenied("Bash", {"command": 'git commit --allow-empty -m "retrigger"'}, needle="gh run rerun")
        self.assertGuardAllowed("Bash", {"command": 'git commit -m "real fix"'})

        for cmd in ("gh pr merge 42 --squash", "gh pr merge 42 --merge", "gh pr merge 42 --auto --squash"):
            with self.subTest(cmd=cmd):
                self.assertGuardDenied("Bash", {"command": cmd}, needle="ship.sh")
        self.assertGuardAllowed("Bash", {"command": "~/dotfiles/script/ship.sh 42"})

        qa_t = self.worker_transcript("qa-sdet")
        self.assertGuardDenied("Bash", {"command": "xcodebuild test -scheme App"}, transcript=qa_t, needle="-only-testing:")
        self.assertGuardDenied(
            "Bash",
            {"command": "~/dotfiles/script/heavy-gate.sh --weight 2 -- xcodebuild test -scheme App"},
            transcript=qa_t,
            needle="-only-testing:",
        )
        self.assertGuardAllowed("Bash", {"command": "xcodebuild test -scheme App -only-testing:AppTests/LoginTests"}, transcript=qa_t)
        self.assertGuardAllowed("Bash", {"command": "xcodebuild build -scheme App"}, transcript=qa_t)
        self.assertGuardAllowed("Bash", {"command": "xcodebuild test -scheme App"}, transcript=dev_t)

    # R5: per-role write/command boundaries
    def test_r5_coordinator_state_brief_paths_only(self):
        coord_t = self.coord_transcript()
        self.assertGuardDenied("Write", {"file_path": os.path.join(self.repo, "src/app.ts"), "content": "x"}, transcript=coord_t, needle="worker-startup.sh")
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.home, ".claude/state/elon-owner-asks.md"), "content": "x"}, transcript=coord_t)
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.home, "agent-state/briefs/1.md"), "content": "x"}, transcript=coord_t)
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.home, ".cache/agent-team/tmp/note.md"), "content": "x"}, transcript=coord_t)

    def test_r5_architect_pm_no_code_and_no_intent_acceptance(self):
        pm_t = self.worker_transcript("architect-pm")
        self.assertGuardDenied("Write", {"file_path": os.path.join(self.repo, "web/src/app.ts"), "content": "x"}, transcript=pm_t)
        self.assertGuardDenied("Edit", {"file_path": os.path.join(self.repo, "script/foo.sh"), "old_string": "a", "new_string": "b"}, transcript=pm_t)
        intent_path = os.path.join(self.repo, "docs/intent/demo/intent.md")
        self.assertGuardDenied(
            "Write",
            {"file_path": intent_path, "content": "# Demo\nStatus: Accepted 2026-12-29\n"},
            transcript=pm_t,
            needle="Proposed",
        )
        self.assertGuardDenied(
            "Edit",
            {"file_path": intent_path, "old_string": "Status: Proposed 2026-12-29", "new_string": "Status: Rejected 2026-12-29"},
            transcript=pm_t,
            needle="Proposed",
        )
        self.assertGuardDenied(
            "Write",
            {"file_path": intent_path, "content": "# Demo\n**Status:** Accepted 2026-12-29\n"},
            transcript=pm_t,
            needle="Proposed",
        )
        self.assertGuardDenied("Bash", {"command": "echo x > web/src/app.ts"}, transcript=pm_t, needle="architect-pm")
        self.assertGuardAllowed(
            "Write",
            {"file_path": intent_path, "content": "# Demo\nStatus: Proposed 2026-12-29\n"},
            transcript=pm_t,
        )

    def test_r5_architect_pm_intent_status_resulting_file_and_bash_writes(self):
        pm_t = self.worker_transcript("architect-pm", name="pm-intent-rework.jsonl")
        intent_path = os.path.join(self.repo, "docs/intent/demo/intent.md")
        os.makedirs(os.path.dirname(intent_path), exist_ok=True)
        with open(intent_path, "w", encoding="utf-8") as fh:
            fh.write("# Demo\n\nStatus: Proposed 2026-12-29\n\nBody text.\n")
        docs_x = os.path.join(self.repo, "docs/x.md")
        with open(docs_x, "w", encoding="utf-8") as fh:
            fh.write("# X\n")

        # Short edits and MultiEdit judged on resulting file, including `· Accepted` form
        for label, tool, payload in (
            (
                "short-accept",
                "Edit",
                {"file_path": intent_path, "old_string": "Proposed 2026-12-29", "new_string": "Accepted 2026-12-29"},
            ),
            (
                "short-reject",
                "Edit",
                {"file_path": intent_path, "old_string": "Proposed", "new_string": "Rejected"},
            ),
            (
                "append-dot-accept",
                "Edit",
                {
                    "file_path": intent_path,
                    "old_string": "Proposed 2026-12-29",
                    "new_string": "Proposed 2026-12-29 · Accepted 2026-12-30",
                },
            ),
            (
                "multiedit-second-accepts",
                "MultiEdit",
                {
                    "file_path": intent_path,
                    "edits": [
                        {"old_string": "Body text.", "new_string": "Updated body."},
                        {"old_string": "Proposed 2026-12-29", "new_string": "Accepted 2026-12-29"},
                    ],
                },
            ),
            (
                "write-dot-accept",
                "Write",
                {"file_path": intent_path, "content": "# Demo\nStatus: Proposed 2026-12-29 · Accepted 2026-12-30\n"},
            ),
        ):
            with self.subTest(case=label):
                self.assertGuardDenied(tool, payload, transcript=pm_t, needle="Proposed")

        # Bash content writes under docs/intent/** refused and point to Write or Edit
        for cmd in (
            f"cat > {intent_path} <<'EOF'\n# Demo\nStatus: Accepted 2026-12-29\nEOF",
            f"printf 'Status: Accepted 2026-12-29\\n' >> {intent_path}",
            f"cp docs/x.md {intent_path}",
            f"sed -i 's/Proposed/Accepted/' {intent_path}",
        ):
            with self.subTest(cmd=cmd):
                self.assertGuardDenied("Bash", {"command": cmd}, transcript=pm_t, needle="Write or Edit")

        # Allowed edits and non-content Bash commands
        self.assertGuardAllowed(
            "Edit",
            {"file_path": intent_path, "old_string": "Body text.", "new_string": "Clearer body text."},
            transcript=pm_t,
        )
        self.assertGuardAllowed(
            "Edit",
            {"file_path": intent_path, "old_string": "Body text.", "new_string": "Accepted by users during testing."},
            transcript=pm_t,
        )
        self.assertGuardAllowed("Bash", {"command": "mkdir -p docs/intent/new"}, transcript=pm_t)
        self.assertGuardAllowed("Bash", {"command": f"cat {intent_path}"}, transcript=pm_t)

        # Body edit on an already Accepted file stays allowed
        with open(intent_path, "w", encoding="utf-8") as fh:
            fh.write("# Demo\n\nStatus: Proposed 2026-12-29 · Accepted 2026-12-30\n\nBody text.\n")
        self.assertGuardAllowed(
            "Edit",
            {"file_path": intent_path, "old_string": "Body text.", "new_string": "Clarified body text."},
            transcript=pm_t,
        )

        # Existing intent file that cannot be read must be refused
        if os.geteuid() != 0:
            unreadable = os.path.join(self.repo, "docs/intent/demo/unreadable.md")
            with open(unreadable, "w", encoding="utf-8") as fh:
                fh.write("# Demo\nStatus: Proposed 2026-12-29\n")
            os.chmod(unreadable, 0)
            self.addCleanup(os.chmod, unreadable, 0o600)
            self.assertGuardDenied(
                "Edit",
                {"file_path": unreadable, "old_string": "Body", "new_string": "New"},
                transcript=pm_t,
                needle="read",
            )

    def test_r5_r9_sed_inplace_rm_and_mv_sources(self):
        for rel in ("web/src/app.ts", "src/allowed.ts", "docs/x.md"):
            full = os.path.join(self.repo, rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as fh:
                fh.write("const a = 1;\n")
            subprocess.run(["git", "-C", self.repo, "add", rel], check=True)
        subprocess.run(["git", "-C", self.repo, "commit", "-qm", "add fixture files"], check=True)

        roles = [
            ("coordinator", self.coord_transcript("coord-r5r9.jsonl"), "worker-startup.sh"),
            ("architect-pm", self.worker_transcript("architect-pm", name="pm-r5r9.jsonl"), "architect-pm"),
            ("ux-uat", self.worker_transcript("ux-uat", name="ux-r5r9.jsonl"), "fileServer/sales"),
            ("secops-finops", self.worker_transcript("secops-finops", name="sec-r5r9.jsonl"), "read-only"),
            (
                "scoped-builder",
                self.worker_transcript("fullstack-dev", extra_brief="## Allowed files\n- src/allowed.ts\n", name="dev-r5r9.jsonl"),
                "Allowed files",
            ),
        ]
        deny_cmds = (
            "sed -i 's/a/b/' web/src/app.ts",
            "sed -i '' 's/a/b/' web/src/app.ts",
            "sed -i.bak -e 's/a/b/' web/src/app.ts",
            "sed -Ei 's/a/b/' web/src/app.ts",
            "sed --in-place 's/a/b/' web/src/app.ts",
            "rm web/src/app.ts",
            "rm -rf web/src",
            "mv web/src/app.ts ~/.cache/agent-team/tmp/x",
        )
        allow_cmds = (
            "sed -n 1p web/src/app.ts",
            "rm -f ~/.cache/agent-team/tmp/x 2>/dev/null",
            "rm -rf node_modules",
            "rm -rf /tmp/old",
        )
        for role_name, transcript, needle in roles:
            for cmd in deny_cmds:
                with self.subTest(role=role_name, deny_cmd=cmd):
                    self.assertGuardDenied("Bash", {"command": cmd}, transcript=transcript, needle=needle)
            for cmd in allow_cmds:
                with self.subTest(role=role_name, allow_cmd=cmd):
                    self.assertGuardAllowed("Bash", {"command": cmd}, transcript=transcript)

        scoped_t = roles[-1][1]
        for cmd in (
            "sed -i 's/a/b/' src/allowed.ts",
            "sed -i '' -e 's/a/b/' src/allowed.ts",
            "rm src/allowed.ts",
        ):
            with self.subTest(role="scoped-builder", allow_cmd=cmd):
                self.assertGuardAllowed("Bash", {"command": cmd}, transcript=scoped_t)

        pm_t = roles[1][1]
        self.assertGuardAllowed("Bash", {"command": "sed -i '' 's/a/b/' docs/x.md"}, transcript=pm_t)

    def test_r5_qa_sdet_no_git_push(self):
        qa_t = self.worker_transcript("qa-sdet")
        self.assertGuardDenied("Bash", {"command": "git push origin feat/x"}, transcript=qa_t, needle="post-verdict.sh")
        self.assertGuardAllowed("Bash", {"command": "git diff origin/main"}, transcript=qa_t)

    def test_r5_ux_uat_sales_and_cache_only(self):
        ux_t = self.worker_transcript("ux-uat")
        self.assertGuardDenied("Write", {"file_path": os.path.join(self.repo, "web/src/Button.tsx"), "content": "x"}, transcript=ux_t, needle="fileServer/sales")
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.repo, "fileServer/sales/mockup.html"), "content": "x"}, transcript=ux_t)
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.home, ".cache/agent-team/screenshots/a.png"), "content": "x"}, transcript=ux_t)

    def test_r5_release_manager_deploy_mode_vs_ops_mode(self):
        deploy_t = self.worker_transcript("release-manager", extra_brief="Run /deploy staging for latest main.\n", name="rm-deploy.jsonl")
        self.assertGuardDenied("Bash", {"command": 'git commit -m "hotfix"'}, transcript=deploy_t, needle="deploy")
        self.assertGuardDenied("Bash", {"command": 'gh pr create --title x --body y'}, transcript=deploy_t, needle="deploy")
        self.assertGuardDenied("Write", {"file_path": os.path.join(self.repo, "web/src/app.ts"), "content": "x"}, transcript=deploy_t, needle="deploy")
        self.assertGuardAllowed("Bash", {"command": "git status"}, transcript=deploy_t)

        ops_t = self.worker_transcript("release-manager", extra_brief="Refs mingster/dotfiles#3179\nrole:ops ticket\n## Allowed files\n- script/foo.sh\n", name="rm-ops.jsonl")
        self.assertGuardAllowed("Bash", {"command": 'git commit -m "ops fix"'}, transcript=ops_t)
        self.assertGuardAllowed("Bash", {"command": 'gh pr create --title x --body y'}, transcript=ops_t)
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.repo, "script/foo.sh"), "content": "x"}, transcript=ops_t)

    def test_r5_secops_finops_readonly_and_workers_no_run_use(self):
        sec_t = self.worker_transcript("secops-finops")
        self.assertGuardDenied("Write", {"file_path": os.path.join(self.repo, "web/src/pay.ts"), "content": "x"}, transcript=sec_t, needle="read-only")
        self.assertGuardDenied("Bash", {"command": 'git commit -m "edit"'}, transcript=sec_t, needle="read-only")
        self.assertGuardAllowed("Bash", {"command": "git log -n 3"}, transcript=sec_t)
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.home, ".cache/agent-team/tmp/audit.md"), "content": "x"}, transcript=sec_t)

        dev_t = self.worker_transcript("fullstack-dev")
        coord_t = self.coord_transcript()
        self.assertGuardDenied("Bash", {"command": "orca orchestration run-use --id run_123"}, transcript=dev_t, needle="coordinator")
        self.assertGuardAllowed("Bash", {"command": "orca orchestration run-use --id run_123"}, transcript=coord_t)

    # R6: refuse fullstack-dev and qa-sdet running builds/simulators/tests over ssh
    def test_r6_remote_ssh_build_sim_test_denied_for_dev_and_qa(self):
        for role in ("fullstack-dev", "qa-sdet"):
            t = self.worker_transcript(role, name=f"r6-{role}.jsonl")
            for cmd in (
                'ssh blueDevil "cd ~/app && bun test"',
                'ssh mac-mini "xcodebuild test -scheme App -only-testing:T/S"',
                'ssh mac-mini "xcrun simctl boot UDID"',
                'ssh linux1 "bun run build"',
                'ssh linux1 "npx playwright test"',
            ):
                with self.subTest(role=role, cmd=cmd):
                    self.assertGuardDenied("Bash", {"command": cmd}, transcript=t, needle="coordinator")
            self.assertGuardAllowed("Bash", {"command": 'ssh blueDevil "uptime"'}, transcript=t)
        rm_t = self.worker_transcript("release-manager", extra_brief="role:ops\n", name="r6-rm.jsonl")
        self.assertGuardAllowed("Bash", {"command": 'ssh staging-box "bun run build"'}, transcript=rm_t)

    # R7: block pass show, security find-*-password -w, and release-manager escalations without Checked stores:
    def test_r7_secret_readers_and_rm_checked_stores(self):
        self.assertGuardDenied("Bash", {"command": "pass show prod/smtp-password"}, needle="pass ls")
        self.assertGuardAllowed("Bash", {"command": "pass ls"})

        self.assertGuardDenied("Bash", {"command": "security find-generic-password -s smtp -w"}, needle="-w")
        self.assertGuardDenied("Bash", {"command": "security find-internet-password -s example.com -gw"}, needle="-w")
        self.assertGuardAllowed("Bash", {"command": "security find-generic-password -s smtp"})
        self.assertGuardAllowed("Bash", {"command": "security dump-keychain"})

        rm_t = self.worker_transcript("release-manager", extra_brief="Run /deploy staging\n", name="r7-rm.jsonl")
        self.assertGuardDenied(
            "Bash",
            {"command": 'orca orchestration send --from term_1 --type escalation --subject "Missing SMTP secret" --body "Need SMTP token from owner"'},
            transcript=rm_t,
            needle="Checked stores:",
        )
        self.assertGuardDenied(
            "Bash",
            {"command": 'orca orchestration ask --from term_1 --question "Can owner provide missing API credential?"'},
            transcript=rm_t,
            needle="Checked stores:",
        )
        self.assertGuardAllowed(
            "Bash",
            {
                "command": (
                    'orca orchestration send --from term_1 --type escalation '
                    '--subject "Missing SMTP secret" '
                    '--body "Checked stores: hosts=blueDevil; ~/.config=none; /opt/secrets-gate=none; '
                    'pass=none; keychain=none; sibling=none; reason=new external credential"'
                )
            },
            transcript=rm_t,
        )
        self.assertGuardAllowed(
            "Bash",
            {"command": 'orca orchestration send --from term_1 --type escalation --subject "Build failed" --body "Smoke test did not pass on staging env"'},
            transcript=rm_t,
        )

    # R8: issue close completed without PR, removing status:進行中 while active worker holds issue, /tmp/ scratch writes & mv node_modules
    def test_r8_issue_close_in_progress_and_tmp_scratch(self):
        self.assertGuardDenied("Bash", {"command": "gh issue close 123"}, needle="PR")
        self.assertGuardDenied("Bash", {"command": 'gh issue close 123 --comment "all done"'}, needle="PR")
        self.assertGuardAllowed("Bash", {"command": 'gh issue close 123 --comment "Fixed in merged PR #456"'})
        self.assertGuardAllowed("Bash", {"command": 'gh issue close 123 --comment "Merged https://github.com/mingster/dotfiles/pull/456"'})
        self.assertGuardAllowed("Bash", {"command": 'gh issue close 123 --reason "not planned" --comment "duplicate"'})

        # R8: full Orca worker-list rows joined to task-list --run <id>, plus workspace fallback and fail-closed
        orca_log = os.path.join(self.tmp, "orca-calls.log")
        self.write_fake_bin(
            "orca",
            f'''echo "$*" >> "{orca_log}"
sub="${{2:-}}"
has_full=0; has_remote=0; has_active=0; run_id=""; cursor=""
args=("$@")
i=0
while [ $i -lt ${{#args[@]}} ]; do
  case "${{args[$i]}}" in
    --full) has_full=1 ;;
    --include-remote) has_remote=1 ;;
    --terminal-state)
      if [ "${{args[$((i+1))]:-}}" = "active" ]; then has_active=1; fi
      i=$((i+1)) ;;
    --run) run_id="${{args[$((i+1))]:-}}"; i=$((i+1)) ;;
    --cursor) cursor="${{args[$((i+1))]:-}}"; i=$((i+1)) ;;
  esac
  i=$((i+1))
done
case "$sub" in
  worker-list)
    if [ "$has_full" -eq 1 ] && [ "$has_remote" -eq 1 ] && [ "$has_active" -eq 1 ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[{{"dispatchId":"ctx_live","runId":"run_test1","taskId":"task_123","workerState":"ready","terminalState":"active","projection":{{"host":{{"kind":"local","id":"local"}},"workspace":{{"id":"ws_0::/workspaces/example/ws_0"}}}}}}],"scope":{{"source":"all"}},"page":{{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[],"scope":{{"source":"all"}}}}}}
JSON
    fi
    ;;
  task-list)
    if [ "$run_id" = "run_test1" ] && [ "$has_full" -eq 1 ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[{{"id":"task_123","run_id":"run_test1","task_title":"#123|fullstack-dev","display_name":"#123|fullstack-dev","spec":"Issue: #123","status":"in_progress","dispatch_id":"ctx_live"}}]}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[]}}}}
JSON
    fi
    ;;
esac''',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="active worker",
        )
        # Whole-number matching: issue 12 must not match a worker on #123
        self.assertGuardAllowed("Bash", {"command": "gh issue edit 12 --remove-label status:進行中"})
        self.assertGuardAllowed("Bash", {"command": "gh issue edit 999 --remove-label status:進行中"})
        with open(orca_log, encoding="utf-8") as fh:
            wl_lines = [ln.strip() for ln in fh if " worker-list " in f" {ln.strip()} "]
        self.assertTrue(wl_lines)
        for ln in wl_lines:
            self.assertIn("--include-remote", ln)
            self.assertIn("--terminal-state active", ln)
            self.assertIn("--full", ln)

        # Workspace fallback when task row is missing (uses projection.workspace.id)
        self.write_fake_bin(
            "orca",
            '''sub="${2:-}"
case "$sub" in
  worker-list)
    cat <<'JSON'
{"ok":true,"result":{"workers":[{"dispatchId":"ctx_ws","runId":"run_test2","taskId":"task_missing","workerState":"ready","terminalState":"active","projection":{"host":{"kind":"local","id":"local"},"workspace":{"id":"ws_1::/workspaces/dotfiles/dotfiles-123-r2"}}}],"scope":{"source":"all"},"page":{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}
JSON
    ;;
  task-list)
    cat <<'JSON'
{"ok":true,"result":{"tasks":[]}}
JSON
    ;;
esac''',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="active worker",
        )
        self.assertGuardAllowed("Bash", {"command": "gh issue edit 12 --remove-label status:進行中"})

        # Fail closed when orca exits non-zero
        self.write_fake_bin("orca", "exit 1")
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="worker list",
        )

        # Fail closed when orca outputs invalid JSON
        self.write_fake_bin("orca", 'echo "not valid json"')
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="worker list",
        )

        # Settled row allows label removal (full row shape uses workerState)
        self.write_fake_bin(
            "orca",
            '''sub="${2:-}"
case "$sub" in
  worker-list)
    cat <<'JSON'
{"ok":true,"result":{"workers":[{"dispatchId":"ctx_done","runId":"run_test1","taskId":"task_123","workerState":"succeeded","terminalState":"released","projection":{"host":{"kind":"local","id":"local"},"workspace":{"id":"ws_2::/workspaces/dotfiles/issue-123"}}}],"scope":{"source":"all"},"page":{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}
JSON
    ;;
  task-list)
    cat <<'JSON'
{"ok":true,"result":{"tasks":[{"id":"task_123","run_id":"run_test1","task_title":"#123|fullstack-dev","display_name":"#123|fullstack-dev","spec":"Issue: #123","status":"completed","dispatch_id":"ctx_done"}]}}
JSON
    ;;
esac''',
        )
        self.assertGuardAllowed("Bash", {"command": "gh issue edit 123 --remove-label status:進行中"})

        # Empty worker-list allows label removal
        self.write_fake_bin(
            "orca",
            'cat <<\'JSON\'\n{"ok":true,"result":{"workers":[],"scope":{"source":"all"},"page":{"limit":100,"total":0,"hasMore":false,"nextCursor":null}}}\nJSON',
        )
        self.assertGuardAllowed("Bash", {"command": "gh issue edit 123 --remove-label status:進行中"})

        for cmd in (
            "echo hi > /tmp/adhoc.txt",
            "mkdir -p /tmp/my-scratch",
            "touch /tmp/foo.log",
            "mv web/node_modules /tmp/nm-old",
        ):
            with self.subTest(cmd=cmd):
                self.assertGuardDenied("Bash", {"command": cmd}, needle="~/.cache/agent-team/")
        self.assertGuardDenied("Write", {"file_path": "/tmp/adhoc.md", "content": "hi"}, needle="~/.cache/agent-team/")

        # _live-check exemption and central cache happy path
        self.assertGuardAllowed("Bash", {"command": "mkdir -p /tmp/app_live-check && echo ok > /tmp/app_live-check/run.log"})
        self.assertGuardAllowed("Write", {"file_path": "/tmp/app_live-check/state.json", "content": "{}"})
        self.assertGuardAllowed("Bash", {"command": "echo hi > ~/.cache/agent-team/tmp/notes.txt"})
        self.assertGuardAllowed("Bash", {"command": "cat /tmp/existing.log"})

    def _assert_orca_worker_list_flags(self, log_path):
        with open(log_path, encoding="utf-8") as fh:
            lines = [ln.strip() for ln in fh if ln.strip()]
        wl_lines = [ln for ln in lines if " worker-list " in f" {ln} "]
        self.assertTrue(wl_lines, f"expected worker-list call in {lines}")
        for ln in wl_lines:
            self.assertIn("--include-remote", ln)
            self.assertIn("--terminal-state active", ln)
            self.assertIn("--full", ln)
        return lines

    # R8 redesign contract: remote hosts, all Runs, pagination, warnings, missing task+workspace, title/Refs precedence
    def test_r8_orca_worker_sweep_contract(self):
        # 1. Remote live worker with no workspace and no terminal, returned only with --include-remote
        log_remote = os.path.join(self.tmp, "orca-remote.log")
        self.write_fake_bin(
            "orca",
            f'''echo "$*" >> "{log_remote}"
sub="${{2:-}}"
has_full=0; has_remote=0; has_active=0; run_id=""
args=("$@")
i=0
while [ $i -lt ${{#args[@]}} ]; do
  case "${{args[$i]}}" in
    --full) has_full=1 ;;
    --include-remote) has_remote=1 ;;
    --terminal-state)
      if [ "${{args[$((i+1))]:-}}" = "active" ]; then has_active=1; fi
      i=$((i+1)) ;;
    --run) run_id="${{args[$((i+1))]:-}}"; i=$((i+1)) ;;
  esac
  i=$((i+1))
done
case "$sub" in
  worker-list)
    if [ "$has_full" -eq 1 ] && [ "$has_remote" -eq 1 ] && [ "$has_active" -eq 1 ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[{{"dispatchId":"ctx_remote","runId":"run_rem","taskId":"task_rem","workerState":"ready","terminalState":"active","projection":{{"host":{{"kind":"remote","id":"mini2"}}}}}}],"scope":{{"source":"all"}},"page":{{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[],"scope":{{"source":"all"}}}}}}
JSON
    fi
    ;;
  task-list)
    if [ "$run_id" = "run_rem" ] && [ "$has_full" -eq 1 ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[{{"id":"task_rem","run_id":"run_rem","task_title":"#123|fullstack-dev","spec":"Refs: mingster/dotfiles#123"}}]}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[]}}}}
JSON
    fi
    ;;
esac''',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="ctx_remote",
        )
        self._assert_orca_worker_list_flags(log_remote)

        # 2. scope.source == bound: first sweep empty, run-list lists 2 Runs, live row only under --run run_second
        log_bound = os.path.join(self.tmp, "orca-bound.log")
        self.write_fake_bin(
            "orca",
            f'''echo "$*" >> "{log_bound}"
sub="${{2:-}}"
has_full=0; has_remote=0; has_active=0; run_id=""
args=("$@")
i=0
while [ $i -lt ${{#args[@]}} ]; do
  case "${{args[$i]}}" in
    --full) has_full=1 ;;
    --include-remote) has_remote=1 ;;
    --terminal-state)
      if [ "${{args[$((i+1))]:-}}" = "active" ]; then has_active=1; fi
      i=$((i+1)) ;;
    --run) run_id="${{args[$((i+1))]:-}}"; i=$((i+1)) ;;
  esac
  i=$((i+1))
done
case "$sub" in
  worker-list)
    if [ "$has_full" -eq 1 ] && [ "$has_remote" -eq 1 ] && [ "$has_active" -eq 1 ] && [ "$run_id" = "run_second" ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[{{"dispatchId":"ctx_run2","taskId":"task_run2","workerState":"ready","terminalState":"active","projection":{{"host":{{"kind":"local","id":"local"}}}}}}],"scope":{{"run":"run_second","source":"flag"}},"page":{{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[],"scope":{{"run":"run_first","source":"bound"}},"page":{{"limit":100,"total":0,"hasMore":false,"nextCursor":null}}}}}}
JSON
    fi
    ;;
  run-list)
    cat <<'JSON'
{{"ok":true,"result":{{"runs":[{{"id":"run_first"}},{{"id":"run_second"}}],"nextCursor":null}}}}
JSON
    ;;
  task-list)
    if [ "$run_id" = "run_second" ] && [ "$has_full" -eq 1 ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[{{"id":"task_run2","run_id":"run_second","task_title":"#123|qa-sdet","spec":"Refs: mingster/dotfiles#123"}}]}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[]}}}}
JSON
    fi
    ;;
esac''',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="ctx_run2",
        )
        lines = self._assert_orca_worker_list_flags(log_bound)
        self.assertTrue(any("run-list" in ln for ln in lines))
        self.assertTrue(any("--run run_second" in ln for ln in lines))

        # 3. Pagination: live row for #123 is on page 2, returned only with --cursor <page1.nextCursor>
        log_page = os.path.join(self.tmp, "orca-page.log")
        self.write_fake_bin(
            "orca",
            f'''echo "$*" >> "{log_page}"
sub="${{2:-}}"
has_full=0; has_remote=0; has_active=0; run_id=""; cursor=""
args=("$@")
i=0
while [ $i -lt ${{#args[@]}} ]; do
  case "${{args[$i]}}" in
    --full) has_full=1 ;;
    --include-remote) has_remote=1 ;;
    --terminal-state)
      if [ "${{args[$((i+1))]:-}}" = "active" ]; then has_active=1; fi
      i=$((i+1)) ;;
    --run) run_id="${{args[$((i+1))]:-}}"; i=$((i+1)) ;;
    --cursor) cursor="${{args[$((i+1))]:-}}"; i=$((i+1)) ;;
  esac
  i=$((i+1))
done
case "$sub" in
  worker-list)
    if [ "$has_full" -eq 1 ] && [ "$has_remote" -eq 1 ] && [ "$has_active" -eq 1 ] && [ "$cursor" = "cur_page2" ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[{{"dispatchId":"ctx_p2","runId":"run_p2","taskId":"task_p2","workerState":"ready","terminalState":"active","projection":{{"host":{{"kind":"remote","id":"mini2"}}}}}}],"scope":{{"source":"all"}},"page":{{"limit":100,"total":2,"hasMore":false,"nextCursor":null}}}}}}
JSON
    elif [ -z "$cursor" ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[{{"dispatchId":"ctx_p1","runId":"run_p1","taskId":"task_p1","workerState":"ready","terminalState":"active","projection":{{"host":{{"kind":"local","id":"local"}},"workspace":{{"id":"ws_1::/workspaces/dotfiles/dotfiles-200"}}}}}}],"scope":{{"source":"all"}},"page":{{"limit":100,"total":2,"hasMore":true,"nextCursor":"cur_page2"}}}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"workers":[],"scope":{{"source":"all"}},"page":{{"limit":100,"total":2,"hasMore":false,"nextCursor":null}}}}}}
JSON
    fi
    ;;
  task-list)
    if [ "$run_id" = "run_p2" ] && [ "$has_full" -eq 1 ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[{{"id":"task_p2","run_id":"run_p2","task_title":"#123|fullstack-dev","spec":"Refs: mingster/dotfiles#123"}}]}}}}
JSON
    elif [ "$run_id" = "run_p1" ] && [ "$has_full" -eq 1 ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[{{"id":"task_p1","run_id":"run_p1","task_title":"#200|fullstack-dev","spec":"Refs: mingster/dotfiles#200"}}]}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[]}}}}
JSON
    fi
    ;;
esac''',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="ctx_p2",
        )
        page_lines = self._assert_orca_worker_list_flags(log_page)
        self.assertTrue(any("--cursor cur_page2" in ln for ln in page_lines))

        # 3b. Repeated cursor fails closed
        self.write_fake_bin(
            "orca",
            'cat <<\'JSON\'\n{"ok":true,"result":{"workers":[],"scope":{"source":"all"},"nextCursor":"cur_loop"}}\nJSON',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="nextCursor",
        )

        # 4. Warning: incomplete observations from a host fails closed
        self.write_fake_bin(
            "orca",
            '''cat <<'JSON'
{"ok":true,"result":{"workers":[],"scope":{"source":"all"},"warnings":["worker observations from mini2 are incomplete: peer_changed"]}}
JSON''',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="incomplete",
        )

        # 4b. Warning: capped paired server listing fails closed
        self.write_fake_bin(
            "orca",
            '''cat <<'JSON'
{"ok":true,"result":{"workers":[],"scope":{"source":"all"},"warnings":["Showing the newest 100 of 150 workers on paired servers"]}}
JSON''',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="newest 100",
        )

        # 5. Live row with no task row and no workspace fails closed naming dispatchId
        self.write_fake_bin(
            "orca",
            '''sub="${2:-}"
case "$sub" in
  worker-list)
    cat <<'JSON'
{"ok":true,"result":{"workers":[{"dispatchId":"ctx_orphan","runId":"run_o","taskId":"task_missing","workerState":"ready","terminalState":"active","projection":{"host":{"kind":"remote","id":"mini2"}}}],"scope":{"source":"all"},"page":{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}
JSON
    ;;
  task-list)
    cat <<'JSON'
{"ok":true,"result":{"tasks":[]}}
JSON
    ;;
esac''',
        )
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 123 --remove-label status:進行中"},
            needle="ctx_orphan",
        )

        # 6. Allow: worker titled #200|fullstack-dev with Refs: mingster/dotfiles#200 and "Blocked by #123" in spec
        log_refs = os.path.join(self.tmp, "orca-refs.log")
        self.write_fake_bin(
            "orca",
            f'''echo "$*" >> "{log_refs}"
sub="${{2:-}}"
run_id=""
args=("$@")
i=0
while [ $i -lt ${{#args[@]}} ]; do
  case "${{args[$i]}}" in
    --run) run_id="${{args[$((i+1))]:-}}"; i=$((i+1)) ;;
  esac
  i=$((i+1))
done
case "$sub" in
  worker-list)
    cat <<'JSON'
{{"ok":true,"result":{{"workers":[{{"dispatchId":"ctx_200","runId":"run_200","taskId":"task_200","workerState":"ready","terminalState":"active","projection":{{"host":{{"kind":"local","id":"local"}},"workspace":{{"id":"ws_2::/workspaces/dotfiles/dotfiles-200"}}}}}}],"scope":{{"source":"all"}},"page":{{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}}}}
JSON
    ;;
  task-list)
    if [ "$run_id" = "run_200" ]; then
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[{{"id":"task_200","run_id":"run_200","task_title":"#200|fullstack-dev","spec":"Refs: mingster/dotfiles#200\\nBlocked by #123 while waiting on review."}}]}}}}
JSON
    else
      cat <<'JSON'
{{"ok":true,"result":{{"tasks":[]}}}}
JSON
    fi
    ;;
esac''',
        )
        self.assertGuardAllowed("Bash", {"command": "gh issue edit 123 --remove-label status:進行中"})
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 200 --remove-label status:進行中"},
            needle="ctx_200",
        )
        self._assert_orca_worker_list_flags(log_refs)

        # 6b. No issue in title: Refs: line wins over rest of spec
        self.write_fake_bin(
            "orca",
            '''sub="${2:-}"
case "$sub" in
  worker-list)
    cat <<'JSON'
{"ok":true,"result":{"workers":[{"dispatchId":"ctx_refonly","runId":"run_r","taskId":"task_r","workerState":"ready","terminalState":"active","projection":{"host":{"kind":"local","id":"local"}}}],"scope":{"source":"all"},"page":{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}
JSON
    ;;
  task-list)
    cat <<'JSON'
{"ok":true,"result":{"tasks":[{"id":"task_r","run_id":"run_r","task_title":"architect-pm","spec":"Refs: mingster/dotfiles#200\\nBlocked by #123."}]}}
JSON
    ;;
esac''',
        )
        self.assertGuardAllowed("Bash", {"command": "gh issue edit 123 --remove-label status:進行中"})
        self.assertGuardDenied(
            "Bash",
            {"command": "gh issue edit 200 --remove-label status:進行中"},
            needle="ctx_refonly",
        )

    def test_r8_gh_issue_edit_urls_multiple_repo_and_flags(self):
        # Fake orca holds a live worker on #123 only
        self.write_fake_bin(
            "orca",
            '''sub="${2:-}"
run_id=""
args=("$@")
i=0
while [ $i -lt ${#args[@]} ]; do
  case "${args[$i]}" in
    --run) run_id="${args[$((i+1))]:-}"; i=$((i+1)) ;;
  esac
  i=$((i+1))
done
case "$sub" in
  worker-list)
    cat <<'JSON'
{"ok":true,"result":{"workers":[{"dispatchId":"ctx_123","runId":"run_123","taskId":"task_123","workerState":"ready","terminalState":"active","projection":{"host":{"kind":"local","id":"local"}}}],"scope":{"source":"all"},"page":{"limit":100,"total":1,"hasMore":false,"nextCursor":null}}}
JSON
    ;;
  task-list)
    if [ "$run_id" = "run_123" ]; then
      cat <<'JSON'
{"ok":true,"result":{"tasks":[{"id":"task_123","run_id":"run_123","task_title":"#123|fullstack-dev","spec":"Refs: #123"}]}}
JSON
    else
      cat <<'JSON'
{"ok":true,"result":{"tasks":[]}}
JSON
    fi
    ;;
esac''',
        )
        for cmd in (
            "gh issue edit https://github.com/o/r/issues/123 --remove-label status:進行中",
            "gh issue edit 12 123 --remove-label status:進行中",
            "gh issue edit '#123' --remove-label status:進行中",
            "gh -R o/r issue edit 123 --remove-label status:進行中",
            "gh issue -R o/r edit 123 --remove-label status:進行中",
            "gh --repo=o/r issue edit 123 --remove-label status:進行中",
        ):
            with self.subTest(deny_cmd=cmd):
                self.assertGuardDenied("Bash", {"command": cmd}, needle="#123")

        for cmd in (
            'gh issue edit "$N" --remove-label status:進行中',
            'gh issue edit 12 "$N" --remove-label status:進行中',
            "gh issue edit --remove-label status:進行中",
        ):
            with self.subTest(unreadable_cmd=cmd):
                self.assertGuardDenied("Bash", {"command": cmd}, needle="could not be read")

        for cmd in (
            "gh issue edit 12 13 --remove-label status:進行中",
            "gh issue edit https://github.com/o/r/issues/12 --remove-label status:進行中",
            "gh issue edit 12 --parent 123 --remove-label status:進行中",
            "gh issue edit --milestone 123 12 --remove-label status:進行中",
        ):
            with self.subTest(allow_cmd=cmd):
                self.assertGuardAllowed("Bash", {"command": cmd})

    # R9: builder edits outside brief Allowed files when scope is known
    def test_r9_builder_allowed_files_scope(self):
        scoped_t = self.worker_transcript("fullstack-dev", extra_brief="## Allowed files\n- src/allowed.ts\n- src/pkg/\n- tests/*.test.ts\n", name="r9-scoped.jsonl")
        self.assertGuardDenied("Edit", {"file_path": os.path.join(self.repo, "src/other.ts"), "old_string": "a", "new_string": "b"}, transcript=scoped_t, needle="Allowed files")
        self.assertGuardDenied("Bash", {"command": "echo x > src/other.ts"}, transcript=scoped_t, needle="Allowed files")
        self.assertGuardDenied("Write", {"file_path": os.path.join(self.repo, "src/active_run.md"), "content": "nested"}, transcript=scoped_t, needle="Allowed files")
        self.assertGuardAllowed("Edit", {"file_path": os.path.join(self.repo, "src/allowed.ts"), "old_string": "a", "new_string": "b"}, transcript=scoped_t)
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.repo, "src/pkg/sub.ts"), "content": "x"}, transcript=scoped_t)
        self.assertGuardAllowed("Bash", {"command": "mkdir -p src/pkg"}, transcript=scoped_t)
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.repo, "tests/foo.test.ts"), "content": "x"}, transcript=scoped_t)
        # Team-required root active_run.md and .scratch/ are always exempt from Allowed files
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.repo, "active_run.md"), "content": "[Blockers]\n"}, transcript=scoped_t)
        self.assertGuardAllowed("Write", {"file_path": os.path.join(self.repo, ".scratch/notes.md"), "content": "tmp\n"}, transcript=scoped_t)
        self.assertGuardAllowed("Bash", {"command": "echo x > .scratch/out.log"}, transcript=scoped_t)

        # Monotonicity: owner-gated path still requires exact match (glob or dir prefix must not bypass check_builder_owner_path)
        wide_t = self.worker_transcript("fullstack-dev", extra_brief="## Allowed files\n- .claude/\n- docs/intent/\n- *\n", name="r9-wide.jsonl")
        self.assertGuardDenied("Edit", {"file_path": os.path.join(self.repo, "docs/intent/a/intent.md"), "old_string": "a", "new_string": "b"}, transcript=wide_t, needle="needs the owner")
        self.assertGuardDenied("Edit", {"file_path": os.path.join(self.repo, ".claude/settings.json"), "old_string": "a", "new_string": "b"}, transcript=wide_t, extra_env={"AGENT_TEAM_SYNC": "1"}, needle="needs the owner")

        unscoped_t = self.worker_transcript("fullstack-dev", extra_brief="Fix the bug.\n", name="r9-unscoped.jsonl")
        self.assertGuardAllowed("Edit", {"file_path": os.path.join(self.repo, "src/any.ts"), "old_string": "a", "new_string": "b"}, transcript=unscoped_t)


class TestGuardBashLiveAllowedFiles(HookTestBase):
    """#3430: a miss on the brief's list reads the live issue, and a builder may not edit that issue."""

    def setUp(self):
        super().setUp()
        self.gh_log = os.path.join(self.tmp, "gh.log")

    def stub_gh(self, body=None, answer=None, tail=""):
        out = os.path.join(self.tmp, "gh-out")
        with open(out, "w", encoding="utf-8") as fh:
            fh.write(answer if answer is not None else json.dumps({"body": body, "url": "https://github.com/o/r/issues/77"}))
        self.write_fake_bin("gh", f"echo \"$*\" >> '{self.gh_log}'\ncat '{out}'\n{tail}")

    def gh_calls(self):
        if not os.path.exists(self.gh_log):
            return []
        with open(self.gh_log, encoding="utf-8") as fh:
            return fh.read().splitlines()

    def builder(self, allowed="- src/allowed.ts\n", refs="Refs o/r#77\n"):
        return self.worker_transcript("fullstack-dev", extra_brief=f"{refs}## Allowed files\n{allowed}\n## Verify\nrun it\n")

    def edit(self, rel):
        return {"file_path": os.path.join(self.repo, rel), "old_string": "a", "new_string": "b"}

    def assertScope(self, allowed_list, allowed=(), refused=()):
        t = self.builder(allowed=allowed_list, refs="")
        for rel in allowed:
            with self.subTest(list=allowed_list, allowed=rel):
                self.assertGuardAllowed("Edit", self.edit(rel), transcript=t)
        for rel in refused:
            with self.subTest(list=allowed_list, refused=rel):
                self.assertGuardDenied("Edit", self.edit(rel), transcript=t, needle="Allowed files")

    def test_brief_path_is_allowed_without_a_gh_call(self):
        self.stub_gh(body="## Allowed files\n- src/widened.ts\n")
        self.assertGuardAllowed("Edit", self.edit("src/allowed.ts"), transcript=self.builder())
        self.assertGuardAllowed("Bash", {"command": "echo x > src/allowed.ts"}, transcript=self.builder())
        self.assertEqual(self.gh_calls(), [])

    def test_live_issue_path_is_allowed_for_edit_and_bash(self):
        self.stub_gh(body="## Problem\r\nsrc/problem.ts\r\n\r\n## Allowed files\r\n\r\n- `src/widened.ts`\r\n"
                          "- src/{c,d}.ts\r\n\r\n## Verify\r\nsrc/verify.ts\r\n")
        t = self.builder()
        self.assertGuardAllowed("Edit", self.edit("src/widened.ts"), transcript=t)
        self.assertEqual(len(self.gh_calls()), 1)
        self.assertGuardAllowed("Bash", {"command": "echo x > src/widened.ts"}, transcript=t)
        self.assertGuardAllowed("Edit", self.edit("src/d.ts"), transcript=t)
        for rel in ("src/problem.ts", "src/verify.ts"):
            with self.subTest(refused=rel):
                self.assertGuardDenied("Edit", self.edit(rel), transcript=t, needle="o/r#77 does not list it")

    def test_one_command_reads_the_live_issue_once(self):
        self.stub_gh(body="## Allowed files\n- src/c.ts\n- src/d.ts\n")
        self.assertGuardAllowed("Bash", {"command": "echo x > src/c.ts; echo x > src/d.ts"}, transcript=self.builder())
        self.assertEqual(len(self.gh_calls()), 1)

    def test_refs_line_forms_name_the_issue(self):
        self.stub_gh(body="## Allowed files\n- src/widened.ts\n")
        for refs, want in (
            ("Refs #77\n", "issue view 77 --json"),
            ("Refs: o/r#77\n", "issue view 77 -R o/r --json"),
            ("Refs o/r#77, o/r#78\nRefs o/r#79\n", "issue view 77 -R o/r --json"),
            ("Refs dotfiles#77\n", "issue view 77 -R me/dotfiles --json"),
        ):
            with self.subTest(refs=refs):
                self.assertGuardAllowed("Edit", self.edit("src/widened.ts"), transcript=self.builder(refs=refs),
                                        extra_env={"DOTFILES_REPO": "me/dotfiles"})
                self.assertIn(want, self.gh_calls()[-1])

    def test_live_issue_miss_or_no_answer_is_refused(self):
        good = {"body": "## Allowed files\n- src/widened.ts\n"}
        for name, stub, needle in (
            ("omits the path", {"body": "## Allowed files\n- src/else.ts\n"}, "does not list it"),
            ("star bullets", {"body": "## Allowed files\n* src/else.ts\n"}, "does not list it"),
            ("no section", {"body": "src/widened.ts"}, "does not list it"),
            ("exit 1", {**good, "tail": "exit 1"}, "could not be read"),
            ("timeout", {**good, "tail": "exec sleep 30"}, "could not be read"),
            ("invalid JSON", {"answer": "not json"}, "could not be read"),
            ("not an object", {"answer": "[]"}, "could not be read"),
            ("null body", {"answer": '{"body": null}'}, "could not be read"),
            ("a pull request", {"answer": json.dumps({**good, "url": "https://github.com/o/r/pull/77"})}, "could not be read"),
        ):
            with self.subTest(case=name):
                self.stub_gh(**stub)
                self.assertGuardDenied("Edit", self.edit("src/widened.ts"), transcript=self.builder(), needle=needle)
        self.stub_gh(**good, tail="exit 1")
        self.assertGuardDenied("Bash", {"command": "echo x > src/widened.ts"}, transcript=self.builder(), needle="could not be read")

    def test_brief_with_no_issue_is_refused_without_a_gh_call(self):
        self.stub_gh(body="## Allowed files\n- src/widened.ts\n")
        self.assertGuardDenied("Edit", self.edit("src/widened.ts"), transcript=self.builder(refs=""), needle="names no issue")
        self.assertEqual(self.gh_calls(), [])

    def test_owner_path_in_the_live_issue_only_still_needs_the_owner(self):
        self.stub_gh(body="## Allowed files\n- docs/intent/a/intent.md\n")
        t = self.builder()
        self.assertGuardDenied("Edit", self.edit("docs/intent/a/intent.md"), transcript=t, needle="needs the owner")
        self.assertGuardDenied("Bash", {"command": "echo x > docs/intent/a/intent.md"}, transcript=t, needle="needs the owner")

    def test_builder_may_not_edit_an_issue(self):
        t = self.builder()
        for cmd in (
            "gh issue edit 77 --body x",
            "gh issue edit 77 --body-file b.md",
            "gh issue edit 77 --add-label bug",
            "gh -R o/r issue edit 77 --body-file b.md",
            "gh issue -R o/r edit 77 -F b.md",
            "cd . && gh issue edit 77 --body x",
            "bash -c 'gh issue edit 77 --body x'",
            "gh api -X PATCH repos/o/r/issues/77 -f body=x",
            "gh api --method PATCH /repos/o/r/issues/77 --input b.json",
            "gh api --method=patch repos/o/r/issues/77 -f body=x",
            "gh api repos/o/r/issues/77 -XPATCH -F body=@b.md",
            "gh api repos/{owner}/{repo}/issues/77 -X PATCH -f body=x",
            "gh api https://api.github.com/repos/o/r/issues/77 -X PATCH -f body=x",
            'gh api "repos/$REPO/issues/$N" -X PATCH -f body=x',
            "gh api repos/o/r/issues/77 -f body=x",
            "gh api -X GET repos/o/r/issues/77 -X PATCH -f body=x",
            "gh api graphql -f query='mutation { updateIssue(input: {id: \"I_1\", body: \"x\"}) { issue { id } } }'",
        ):
            with self.subTest(deny_cmd=cmd):
                self.assertGuardDenied("Bash", {"command": cmd}, transcript=t, needle="refused for a builder")
        for cmd in (
            "gh issue view 77",
            "gh issue comment 77 --body 'gh issue edit 77'",
            "gh api repos/o/r/issues/77",
            "gh api repos/{owner}/{repo}/issues/77 --jq .body",
            "gh api -X GET repos/o/r/issues/77 -f per_page=1",
            "gh api repos/o/r/issues/77/comments -f body=x",
            "gh api -X PATCH repos/o/r/issues/comments/5 -f body=x",
            "gh api -X PATCH repos/o/r/pulls/5 -f body=x",
            "gh pr edit 5 --body-file b.md",
        ):
            with self.subTest(allow_cmd=cmd):
                self.assertGuardAllowed("Bash", {"command": cmd}, transcript=t)

    def test_architect_pm_may_still_edit_an_issue(self):
        t = self.worker_transcript("architect-pm")
        for cmd in ("gh issue edit 77 --body-file b.md", "gh api -X PATCH repos/o/r/issues/77 -f body=x"):
            with self.subTest(cmd=cmd):
                self.assertGuardAllowed("Bash", {"command": cmd}, transcript=t)

    def test_route_segments_and_braces_match_as_written(self):
        base = "web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)"
        self.assertScope(f"- {base}/waitlist/components/\n",
                         allowed=[f"{base}/waitlist/components/a.tsx", f"{base}/waitlist/components/sub/b.tsx"],
                         refused=[f"{base}/waitlist/page.tsx", f"{base}/orders/components/a.tsx"])
        self.assertScope("- web/src/app/[storeId]/*.tsx\n",
                         allowed=["web/src/app/[storeId]/page.tsx"],
                         refused=["web/src/app/s/page.tsx", "web/src/app/[storeId]/page.css"])
        self.assertScope("- `web/src/{a,b}.ts`\n", allowed=["web/src/a.ts", "web/src/b.ts"], refused=["web/src/c.ts"])
        self.assertScope("- web/src/app/(dashboard)\n",
                         allowed=["web/src/app/(dashboard)/page.tsx"], refused=["web/src/app/(routes)/page.tsx"])

    def test_list_punctuation_around_paths(self):
        self.assertScope("* src/a.ts, src/{b,c}.ts,src/d.ts.\n- src/app/(shop).\n- new test (src/e.ts)\n- old one (see src/f.ts).\n",
                         allowed=["src/a.ts", "src/b.ts", "src/c.ts", "src/d.ts", "src/app/(shop)/page.tsx", "src/f.ts"],
                         refused=["src/other.ts"])


class TestWorkerBudgetR20(HookTestBase):
    def setUp(self):
        super().setUp()
        self.worktree = os.path.join(self.home, "orca", "workspaces", "proj", "issue-3179")
        os.makedirs(self.worktree, exist_ok=True)
        self.transcript = self.worker_transcript("qa-sdet", name="wb-qa.jsonl")

    def run_budget(self, cmd, extra_env=None):
        payload = {
            "cwd": self.worktree,
            "session_id": "s-r20",
            "transcript_path": self.transcript,
            "hook_event_name": "PreToolUse",
            "tool_name": "Bash",
            "tool_input": {"command": cmd},
        }
        env = dict(os.environ)
        env["HOME"] = self.home
        env["PATH"] = self.bin + os.pathsep + env.get("PATH", "")
        env.pop("ORCA_TERMINAL_HANDLE", None)
        if extra_env:
            env.update(extra_env)
        res = subprocess.run(
            [sys.executable, WORKER_BUDGET],
            input=json.dumps(payload),
            text=True,
            capture_output=True,
            env=env,
            timeout=20,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        if not res.stdout.strip():
            return "allow", ""
        out = json.loads(res.stdout)["hookSpecificOutput"]
        return out.get("permissionDecision", "allow"), out.get("permissionDecisionReason", "")

    def test_r20_blocks_worker_done_with_running_worktree_dev_server_or_browser(self):
        wt_real = os.path.realpath(self.worktree)
        self.write_fake_bin(
            "ps",
            f'printf "  42421 next dev --dir {wt_real}\\n  42422 /Applications/Google Chrome --remote-debugging-port=9224 --user-data-dir={wt_real}/.browser\\n"',
        )
        wd = (
            "orca orchestration send --from term_17aebd38-8f95-4753-9ca7-ebb5a41c6cd2 "
            "--type worker_done --subject done --body 'All checks passed' "
            "--task-id task_1 --dispatch-id ctx_abc123 --outcome succeeded"
        )
        dec, reason = self.run_budget(wd)
        self.assertEqual(dec, "deny", reason)
        self.assertIn("42421", reason)
        self.assertIn("kill", reason)

        # Simulator process owned by worktree also blocks
        self.write_fake_bin(
            "ps",
            f'printf "  42423 xcrun simctl launch --console {wt_real}/app.app\\n"',
        )
        dec_sim, reason_sim = self.run_budget(wd)
        self.assertEqual(dec_sim, "deny", reason_sim)
        self.assertIn("42423", reason_sim)

        # Sibling worktree with shared prefix (issue-3179 vs issue-31790) must NOT block
        self.write_fake_bin(
            "ps",
            f'printf "  42421 next dev --dir {wt_real}0\\n  42422 next dev --dir /other/worktree\\n"',
        )
        dec2, reason2 = self.run_budget(wd)
        self.assertEqual(dec2, "allow", reason2)

    def test_r20_agent_state_citation_requires_host_or_sha(self):
        self.write_fake_bin("ps", 'printf ""')
        base = (
            "orca orchestration send --from term_17aebd38-8f95-4753-9ca7-ebb5a41c6cd2 "
            "--type worker_done --subject done --task-id task_1 --dispatch-id ctx_abc123 --outcome succeeded "
        )
        # UUID in --from must NOT falsely count as a commit SHA!
        dec, reason = self.run_budget(base + "--body 'Saved report at ~/agent-state/briefs/x.md'")
        self.assertEqual(dec, "deny", reason)
        self.assertIn("agent-state", reason)

        for good_body in (
            "Saved report at niteking:~/agent-state/briefs/x.md",
            "Saved report at ~/agent-state/briefs/x.md (host=blueDevil)",
            "Saved report at ~/agent-state/briefs/x.md commit a1b2c3d",
        ):
            with self.subTest(good_body=good_body):
                dec2, reason2 = self.run_budget(base + f"--body '{good_body}'")
                self.assertEqual(dec2, "allow", reason2)


class TestRuleChecksAndOwnerStopR21(HookTestBase):
    def run_rule_checks(self, event, tool, tool_input, transcript=None):
        payload = {
            "hook_event_name": event,
            "tool_name": tool,
            "tool_input": tool_input,
            "cwd": self.repo,
        }
        if transcript:
            payload["transcript_path"] = transcript
        env = dict(os.environ, HOME=self.home)
        env.pop("WORKER_ROLE", None)
        res = subprocess.run(
            [sys.executable, RULE_CHECKS],
            input=json.dumps(payload),
            text=True,
            capture_output=True,
            env=env,
            timeout=20,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        if not res.stdout.strip():
            return "allow", ""
        out = json.loads(res.stdout)["hookSpecificOutput"]
        return out.get("permissionDecision", "allow"), out.get("permissionDecisionReason", "")

    def test_r21_verdict_review_walk_only_qa_sdet(self):
        dev_t = self.worker_transcript("fullstack-dev")
        qa_t = self.worker_transcript("qa-sdet")
        coord_t = self.coord_transcript()
        for t in (dev_t, coord_t):
            for body in ("Verdict: PASS head=abc", "Review: PASS head=abc", "UX-UI-WALK: PASS mode=delta"):
                dec, reason = self.run_rule_checks(
                    "PreToolUse", "Bash", {"command": f'gh pr comment 10 --body "{body}"'}, transcript=t
                )
                self.assertEqual(dec, "deny", f"expected deny for {body}: {reason}")
                self.assertIn("qa-sdet", reason)
        dec_qa, reason_qa = self.run_rule_checks(
            "PreToolUse", "Bash", {"command": 'gh pr comment 10 --body "Verdict: PASS head=abc"'}, transcript=qa_t
        )
        self.assertEqual(dec_qa, "allow", reason_qa)
        dec_plain, reason_plain = self.run_rule_checks(
            "PreToolUse", "Bash", {"command": 'gh pr comment 10 --body "Addressed comments"'}, transcript=dev_t
        )
        self.assertEqual(dec_plain, "allow", reason_plain)

    def test_r21_gh_issue_create_requires_priority_and_status_labels(self):
        good_body = "Cause: user-bug\nEvidence: repro at script/a.sh:1"
        coord_t = self.coord_transcript()
        for cmd in (
            f'gh issue create --title "bug" --body "{good_body}"',
            f'gh issue create --title "bug" --body "{good_body}" --label P1',
            f'gh issue create --title "bug" --body "{good_body}" --label needs-triage',
        ):
            with self.subTest(cmd=cmd):
                dec, reason = self.run_rule_checks("PreToolUse", "Bash", {"command": cmd})
                self.assertEqual(dec, "deny", reason)
                self.assertIn("--label", reason)
        dec_ok, reason_ok = self.run_rule_checks(
            "PreToolUse",
            "Bash",
            {"command": f'gh issue create --title "bug" --body "{good_body}" --label P1 --label needs-triage'},
        )
        self.assertEqual(dec_ok, "allow", reason_ok)
        # Non-coordinator cannot create directly with ready-for-agent (2A); coordinator can.
        dec_non_coord, _ = self.run_rule_checks(
            "PreToolUse",
            "Bash",
            {"command": f'gh issue create --title "bug" --body "{good_body}" -l "P2,ready-for-agent"'},
        )
        self.assertEqual(dec_non_coord, "deny")
        dec_coord, reason_coord = self.run_rule_checks(
            "PreToolUse",
            "Bash",
            {"command": f'gh issue create --title "bug" --body "{good_body}" -l "P2,ready-for-agent"'},
            transcript=coord_t,
        )
        self.assertEqual(dec_coord, "allow", reason_coord)

    def test_r21_support_csm_pii_scan(self):
        csm_t = self.worker_transcript("support-csm")
        fake_ant_api = "-".join(["sk", "ant", "api03", "AbCdEf1234", "GhIjKl5678MnOpQr90"])
        fake_ant_oat = "-".join(["sk", "ant", "oat01", "AbCdEf1234", "GhIjKl5678MnOpQr90"])
        fake_ant_admin = "-".join(["sk", "ant", "admin01", "AbCdEf1234", "GhIjKl5678MnOpQr90"])
        fake_svcacct = "-".join(["sk", "svcacct", "AbCdEf1234", "GhIjKl5678MnOpQr90"])
        fake_proj_early_hyphen = "-".join(["sk", "proj", "ab12", "cd34ef56", "gh78ij90kl12"])
        for body in (
            "Customer email alice@gmail.com needs help",
            "Call back 0912-345-678 for order",
            "User token ghp_1234567890abcdefghij123456 failed",
            f"Customer pasted {fake_ant_api} in ticket",
            f"Customer pasted {fake_ant_oat} in ticket",
            f"Customer pasted {fake_ant_admin} in ticket",
            f"Customer pasted {fake_svcacct} in ticket",
            f"Customer pasted {fake_proj_early_hyphen} in ticket",
        ):
            with self.subTest(body=body):
                dec, reason = self.run_rule_checks(
                    "PreToolUse", "Bash", {"command": f'gh issue comment 5 --body "{body}"'}, transcript=csm_t
                )
                self.assertEqual(dec, "deny", reason)
                self.assertIn("[redacted]", reason)
        dec_ok, reason_ok = self.run_rule_checks(
            "PreToolUse",
            "Bash",
            {"command": 'gh issue comment 5 --body "Customer [redacted] phone [redacted] reported login issue"'},
            transcript=csm_t,
        )
        self.assertEqual(dec_ok, "allow", reason_ok)

    def test_r21_markdown_writes_block_raw_credentials_and_connection_strings(self):
        md_path = os.path.join(self.repo, "docs/notes.md")
        fake_ant_api = "-".join(["sk", "ant", "api03", "AbCdEf1234", "GhIjKl5678MnOpQr90"])
        fake_ant_oat = "-".join(["sk", "ant", "oat01", "AbCdEf1234", "GhIjKl5678MnOpQr90"])
        fake_ant_admin = "-".join(["sk", "ant", "admin01", "AbCdEf1234", "GhIjKl5678MnOpQr90"])
        fake_svcacct = "-".join(["sk", "svcacct", "AbCdEf1234", "GhIjKl5678MnOpQr90"])
        fake_proj_early_hyphen = "-".join(["sk", "proj", "ab12", "cd34ef56", "gh78ij90kl12"])
        for bad in (
            "DB: postgresql://admin:Sup3rS3cret99@db.prod.local:5432/app\n",
            "Token: ghp_1234567890abcdefghij123456\n",
            f"Key: {fake_ant_api}\n",
            f"Key: {fake_ant_oat}\n",
            f"Key: {fake_ant_admin}\n",
            f"Key: {fake_svcacct}\n",
            f"Key: {fake_proj_early_hyphen}\n",
            "-----BEGIN RSA PRIVATE KEY-----\nMIIE...\n",
        ):
            with self.subTest(bad=bad):
                dec, reason = self.run_rule_checks("PreToolUse", "Write", {"file_path": md_path, "content": bad})
                self.assertEqual(dec, "deny", reason)
                self.assertIn("env-peek", reason)
        for good in (
            "DB: postgresql://admin:<password>@localhost:5432/app\n",
            "DB: postgres://user:${DB_PASS}@localhost:5432/app\n",
            "DB: postgres://user:[redacted]@localhost:5432/app\n",
            "DB: postgres://postgres:postgres@localhost:5432/app\n",
            "See docs/task-queue-retry-policy-design.md and risk-assessment-and-mitigation-plan (#task-breakdown-and-acceptance-criteria).\n",
        ):
            with self.subTest(good=good):
                dec, reason = self.run_rule_checks("PreToolUse", "Write", {"file_path": md_path, "content": good})
                self.assertEqual(dec, "allow", reason)

    def run_owner_stop(self, reply, first_user="hello", repo="o/r", stop_hook_active=False):
        script = os.path.join(self.tmp, "owner-decisions.sh")
        with open(script, "w", encoding="utf-8") as fh:
            fh.write('#!/usr/bin/env bash\ncase "$2" in 7) echo "#7: Owner decision: A"; exit 0;; *) exit 1;; esac\n')
        os.chmod(script, os.stat(script).st_mode | stat.S_IXUSR)
        tpath = self.make_transcript(
            first_user,
            name="stop.jsonl",
            extra_records=[{"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": reply}]}}],
        )
        payload = {"transcript_path": tpath, "stop_hook_active": stop_hook_active}
        env = dict(os.environ, HOME=self.home, OWNER_DECISIONS_SCRIPT=script, OWNER_DECISIONS_REPO=repo)
        res = subprocess.run([sys.executable, OWNER_STOP], input=json.dumps(payload), text=True, capture_output=True, env=env, timeout=20)
        self.assertEqual(res.returncode, 0, res.stderr)
        return json.loads(res.stdout) if res.stdout.strip() else None

    def test_r21_owner_stop_quota_leak_fleet_full_and_architect_pm(self):
        # Quota / usage-gate leak blocked
        res1 = self.run_owner_stop("Ran usage-gate.py and Claude quota is at 95% weekly limit.")
        self.assertIsNotNone(res1)
        self.assertEqual(res1["decision"], "block")
        self.assertIn("quota", res1["reason"].lower())

        # Claiming full without fleet-workers.py counts blocked
        res2 = self.run_owner_stop("The fleet is full right now so new work will wait.")
        self.assertIsNotNone(res2)
        self.assertEqual(res2["decision"], "block")
        self.assertIn("fleet-workers.py", res2["reason"])

        # Claiming full WITH fleet-workers.py counts allowed, and non-capacity "full" prose allowed
        res3 = self.run_owner_stop("Fleet is full per fleet-workers.py (18/18, min_active=12, max_workers=18).")
        self.assertIsNone(res3)
        self.assertIsNone(self.run_owner_stop("The worker ran the full test suite and passed."))

        # architect-pm dispatched worker is checked for answered owner decisions
        pm_first = "You are a dispatched worker.\nWorker role: architect-pm\nTriage #7."
        res4 = self.run_owner_stop("Should we take A or B on #7?", first_user=pm_first)
        self.assertIsNotNone(res4)
        self.assertEqual(res4["decision"], "block")
        self.assertIn("already answered on #7", res4["reason"])

        # Regular non-PM dispatched worker stays exempt
        dev_first = "You are a dispatched worker.\nWorker role: fullstack-dev\nBuild #7."
        self.assertIsNone(self.run_owner_stop("Should we take A or B on #7?", first_user=dev_first))

    def test_r21_owner_stop_allows_goal_blocking_resource_asks_and_blocks_routine_chatter(self):
        # Positive paths: explicit goal-blocking resource asks to the owner are allowed
        for allowed_reply in (
            "Claude quota is exhausted and blocking the release goal. Please provide more Claude quota or an extra subscription.",
            "We hit a verified Antigravity quota shortage with no unused fleet accounts, blocking the goal.\n"
            "Could you add an extra subscription or more AI quota so we can continue?",
            "Need you to approve adding a Gemini subscription or quota to unblock #123 (no unused account left).",
            "配額已耗盡（Claude），確認沒有閒置帳號，目前卡住目標。請協助提供額外的 Claude 訂閱或配額。",
            "Claude quota is exhausted on every account and #8 is blocked.\n\nPlease add one Claude subscription.",
        ):
            with self.subTest(allowed=allowed_reply):
                self.assertIsNone(self.run_owner_stop(allowed_reply))

        # Negative paths: routine chatter, percentages, headroom, usage-gate, weekly pool, cooldown stay blocked
        for blocked_reply in (
            "Ran usage-gate.py and Claude quota is at 95% weekly limit.",
            "Claude headroom is low (12% left) and resets in 4h.",
            "Antigravity weekly pool is at 92% right now.",
            "Provider ceiling hit on Claude; waiting out the cooldown.",
            "Claude quota is exhausted and blocking the goal. Please provide more quota (usage-gate.py shows 99%).",
            "Claude quota is depleted.",
            "Claude quota is exhausted and blocking the goal. Please provide an extra subscription.\n\nAntigravity quota is fine.",
            "Claude 配額目前剩餘 95%，週上限預計重置。",
            "Claude quota is healthy and the release goal is on track. Please approve PR #8.",
            "Claude quota is low today. PR #8 is blocked on review. Could you approve it?",
            "Antigravity quota is fine.\nClaude quota is exhausted and blocking #8. Please add a subscription.",
            "Claude quota is exhausted on every account and #8 is blocked.\n\nPlease approve PR #9.",
        ):
            with self.subTest(blocked=blocked_reply):
                res = self.run_owner_stop(blocked_reply)
                self.assertIsNotNone(res)
                self.assertEqual(res["decision"], "block")
                self.assertIn("quota", res["reason"].lower())


class TestSessionStartMd(unittest.TestCase):
    def test_session_start_has_no_dead_orchestrate_reference(self):
        with open(SESSION_START, encoding="utf-8") as fh:
            text = fh.read()
        self.assertIn("{{PROJECT_NAME}}", text)
        self.assertNotIn("pstack Orchestrate", text)
        self.assertNotIn("poteto-mode/playbooks/orchestrate.md", text)
        self.assertIn("multi-phase-plan", text)


if __name__ == "__main__":
    unittest.main()
