"""Tests for guard-bash.py blocking stamped worker writes and mutating git commands in fleet main checkouts (#3156).

Run: python3 -m unittest discover -s templates/agent-team/.claude/hooks/tests -p 'test_guard_main_checkout.py'
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HOOK = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "guard-bash.py"))
ORCA_PREAMBLE = (
    "You are working inside Orca, a multi-agent IDE. You are a dispatched worker.\n"
    "---\n\n=== TASK ===\n"
)


class MainCheckoutGuardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="guard-main-"))
        self.home = os.path.join(self.tmp, "home")
        self.state = os.path.join(self.home, "agent-state")
        self.main_repo = os.path.join(self.tmp, "main-repo")
        self.worktree = os.path.join(self.tmp, "wt-feat")
        os.makedirs(self.state, exist_ok=True)

        subprocess.run(["git", "init", "-q", "-b", "main", self.main_repo], check=True)
        subprocess.run(["git", "-C", self.main_repo, "config", "user.email", "test@example.invalid"], check=True)
        subprocess.run(["git", "-C", self.main_repo, "config", "user.name", "Test"], check=True)
        os.makedirs(os.path.join(self.main_repo, "src"), exist_ok=True)
        with open(os.path.join(self.main_repo, ".gitignore"), "w", encoding="utf-8") as f:
            f.write("fileServer/sales/\n*.local.tmp\n")
        with open(os.path.join(self.main_repo, "src", "app.ts"), "w", encoding="utf-8") as f:
            f.write("export const x = 1;\n")
        subprocess.run(["git", "-C", self.main_repo, "add", ".gitignore", "src/app.ts"], check=True)
        subprocess.run(["git", "-C", self.main_repo, "commit", "-qm", "initial"], check=True)
        subprocess.run(["git", "-C", self.main_repo, "worktree", "add", "-qb", "feat-1", self.worktree], check=True)

        with open(os.path.join(self.state, "fleet-pull.json"), "w", encoding="utf-8") as f:
            json.dump({"hosts": [], "repos": [self.main_repo]}, f)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def make_transcript(self, text):
        path = os.path.join(self.tmp, f"transcript-{abs(hash(text))}.jsonl")
        with open(path, "w", encoding="utf-8") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
        return path

    def run_hook(self, tool, tool_input, cwd, transcript=None):
        payload = {"tool_name": tool, "tool_input": tool_input, "cwd": cwd}
        if transcript:
            payload["transcript_path"] = transcript
        env = dict(os.environ, HOME=self.home, AGENT_STATE_DIR=self.state)
        env.pop("FLEET_PULL_CONFIG", None)
        res = subprocess.run(
            [sys.executable, HOOK],
            input=json.dumps(payload),
            text=True,
            capture_output=True,
            env=env,
            cwd=cwd,
            timeout=20,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        if not res.stdout.strip():
            return None, None
        out = json.loads(res.stdout)["hookSpecificOutput"]
        return out.get("permissionDecision"), out.get("permissionDecisionReason")

    def test_edit_and_write_in_main_clone_denied_for_stamped_worker(self):
        for brief in (
            "Worker role: fullstack-dev\n# task\n",
            f"{ORCA_PREAMBLE}Worker role: fullstack-dev-sensitive\n# task\n",
            "Worker role: qa-sdet\n# verify\n",
        ):
            tr = self.make_transcript(brief)
            for tool in ("Edit", "Write", "MultiEdit"):
                with self.subTest(tool=tool, preamble=brief.startswith("You are")):
                    dec, reason = self.run_hook(
                        tool,
                        {"file_path": os.path.join(self.main_repo, "src", "app.ts")},
                        cwd=self.worktree,
                        transcript=tr,
                    )
                    self.assertEqual(dec, "deny", reason)
                    self.assertIn("main checkout", reason)

    def test_same_edit_in_linked_worktree_is_allowed(self):
        tr = self.make_transcript(f"{ORCA_PREAMBLE}Worker role: fullstack-dev\n# task\n")
        for tool in ("Edit", "Write"):
            with self.subTest(tool=tool):
                dec, reason = self.run_hook(
                    tool,
                    {"file_path": os.path.join(self.worktree, "src", "app.ts")},
                    cwd=self.worktree,
                    transcript=tr,
                )
                self.assertIsNone(dec, reason)

    def test_write_to_gitignored_path_in_main_clone_is_allowed(self):
        tr = self.make_transcript(f"{ORCA_PREAMBLE}Worker role: fullstack-dev\n# task\n")
        for rel in ("fileServer/sales/lead-report.md", "scratch.local.tmp"):
            with self.subTest(rel=rel):
                dec, reason = self.run_hook(
                    "Write",
                    {"file_path": os.path.join(self.main_repo, rel), "content": "ok"},
                    cwd=self.main_repo,
                    transcript=tr,
                )
                self.assertIsNone(dec, reason)

    def test_write_inside_dot_git_in_main_clone_is_denied(self):
        tr = self.make_transcript("Worker role: fullstack-dev\n# task\n")
        dec, reason = self.run_hook(
            "Write",
            {"file_path": os.path.join(self.main_repo, ".git", "config"), "content": "x"},
            cwd=self.main_repo,
            transcript=tr,
        )
        self.assertEqual(dec, "deny", reason)

    def test_mutating_git_commands_denied_in_main_clone_and_allowed_in_worktree(self):
        tr = self.make_transcript(f"{ORCA_PREAMBLE}Worker role: fullstack-dev\n# task\n")
        mutating = (
            "git commit -m 'bad'",
            "git checkout -b bad",
            "git switch -c bad",
            "git merge origin/main",
            "git rebase origin/main",
            "git reset --hard HEAD",
            "git apply patch.diff",
            "git am patch.mbox",
        )
        for cmd in mutating:
            with self.subTest(where="main-cwd", cmd=cmd):
                dec, reason = self.run_hook("Bash", {"command": cmd}, cwd=self.main_repo, transcript=tr)
                self.assertEqual(dec, "deny", f"{cmd} should be denied in main: {reason}")
                self.assertIn("main checkout", reason)
            with self.subTest(where="main-dash-C", cmd=cmd):
                c_cmd = cmd.replace("git ", f"git -C {self.main_repo} ", 1)
                dec, reason = self.run_hook("Bash", {"command": c_cmd}, cwd=self.worktree, transcript=tr)
                self.assertEqual(dec, "deny", f"{c_cmd} should be denied: {reason}")
            with self.subTest(where="worktree", cmd=cmd):
                dec, reason = self.run_hook("Bash", {"command": cmd}, cwd=self.worktree, transcript=tr)
                self.assertIsNone(dec, f"{cmd} should be allowed in worktree: {reason}")

    def test_cd_and_git_env_targeting_main_clone_are_denied(self):
        tr = self.make_transcript("Worker role: fullstack-dev\n# task\n")
        for cmd in (
            f"cd {self.main_repo} && git reset --hard",
            f"GIT_WORK_TREE={self.main_repo} git checkout -- src/app.ts",
            f"git --work-tree={self.main_repo} reset --hard",
            f"git --git-dir={self.main_repo}/.git commit -m bad",
        ):
            with self.subTest(cmd=cmd):
                dec, reason = self.run_hook("Bash", {"command": cmd}, cwd=self.worktree, transcript=tr)
                self.assertEqual(dec, "deny", f"{cmd} should be denied: {reason}")

    def test_read_only_git_commands_allowed_in_main_clone(self):
        tr = self.make_transcript("Worker role: fullstack-dev\n# task\n")
        for cmd in ("git status", "git log -n 5", "git diff", "git worktree list"):
            with self.subTest(cmd=cmd):
                dec, reason = self.run_hook("Bash", {"command": cmd}, cwd=self.main_repo, transcript=tr)
                self.assertIsNone(dec, f"{cmd} should be allowed: {reason}")

    def test_bash_redirect_to_main_denied_unless_gitignored(self):
        tr = self.make_transcript("Worker role: fullstack-dev\n# task\n")
        dec, reason = self.run_hook(
            "Bash",
            {"command": f"echo dirty > {self.main_repo}/src/app.ts"},
            cwd=self.worktree,
            transcript=tr,
        )
        self.assertEqual(dec, "deny", reason)
        dec2, reason2 = self.run_hook(
            "Bash",
            {"command": f"echo ok > {self.main_repo}/fileServer/sales/report.md"},
            cwd=self.worktree,
            transcript=tr,
        )
        self.assertIsNone(dec2, reason2)

    def test_unstamped_coordinator_session_not_blocked_in_main_clone(self):
        tr = self.make_transcript("Please inspect and commit this change.\n")
        dec, reason = self.run_hook(
            "Edit",
            {"file_path": os.path.join(self.main_repo, "src", "app.ts")},
            cwd=self.main_repo,
            transcript=tr,
        )
        self.assertIsNone(dec, reason)
        dec2, reason2 = self.run_hook("Bash", {"command": "git checkout -b human-fix"}, cwd=self.main_repo, transcript=tr)
        self.assertIsNone(dec2, reason2)


if __name__ == "__main__":
    unittest.main()
