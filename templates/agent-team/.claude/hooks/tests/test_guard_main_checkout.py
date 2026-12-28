#!/usr/bin/env python3
"""Tests for guard-bash.py main-checkout worker write and mutating git blocks (#3156)."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest

HOOK = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", "guard-bash.py"))


class MainCheckoutGuardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = os.path.realpath(self.tmp.name)
        self.home = os.path.join(self.root, "home")
        os.makedirs(self.home)
        self.main = os.path.join(self.root, "app")
        self.wt = os.path.join(self.root, "wt-app")
        self.bare = os.path.join(self.root, "origin.git")

        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", self.bare], check=True)
        subprocess.run(["git", "init", "-q", "-b", "main", self.main], check=True)
        subprocess.run(["git", "-C", self.main, "config", "user.email", "test@example.invalid"], check=True)
        subprocess.run(["git", "-C", self.main, "config", "user.name", "Test"], check=True)
        with open(os.path.join(self.main, ".gitignore"), "w", encoding="utf-8") as f:
            f.write("fileServer/sales/\n*.local.log\n")
        with open(os.path.join(self.main, "README.md"), "w", encoding="utf-8") as f:
            f.write("hello\n")
        subprocess.run(["git", "-C", self.main, "add", ".gitignore", "README.md"], check=True)
        subprocess.run(["git", "-C", self.main, "commit", "-qm", "init"], check=True)
        subprocess.run(["git", "-C", self.main, "remote", "add", "origin", self.bare], check=True)
        subprocess.run(["git", "-C", self.main, "push", "-q", "-u", "origin", "main"], check=True)
        subprocess.run(["git", "-C", self.main, "worktree", "add", "-q", "-b", "feat/wt", self.wt, "main"], check=True)

        self.fleet_cfg = os.path.join(self.root, "fleet-pull.json")
        with open(self.fleet_cfg, "w", encoding="utf-8") as f:
            json.dump({"hosts": [], "repos": [self.main]}, f)

        self.worker_transcript = os.path.join(self.root, "worker.jsonl")
        with open(self.worker_transcript, "w", encoding="utf-8") as f:
            f.write(json.dumps({
                "type": "user",
                "message": {"role": "user", "content": "Preamble\n\n=== TASK ===\nWorker role: fullstack-dev\nDo work.\n"},
            }) + "\n")

        self.coord_transcript = os.path.join(self.root, "coord.jsonl")
        with open(self.coord_transcript, "w", encoding="utf-8") as f:
            f.write(json.dumps({
                "type": "user",
                "message": {"role": "user", "content": "Owner hand session.\n"},
            }) + "\n")

    def run_hook(self, payload, cwd=None, extra_env=None):
        env = dict(os.environ)
        env["HOME"] = self.home
        env["FLEET_PULL_CONFIG"] = self.fleet_cfg
        env.pop("ORCA_DISPATCH_ID", None)
        env.pop("WORKER_ROLE", None)
        env.pop("GIT_DIR", None)
        env.pop("GIT_WORK_TREE", None)
        if extra_env:
            env.update(extra_env)
        res = subprocess.run(
            [sys.executable, HOOK],
            input=json.dumps(payload),
            text=True,
            capture_output=True,
            cwd=cwd or self.main,
            env=env,
            timeout=20,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        if not res.stdout.strip():
            return None, None
        out = json.loads(res.stdout)["hookSpecificOutput"]
        return out.get("permissionDecision"), out.get("permissionDecisionReason")

    def test_edit_and_write_in_main_clone_denied_for_stamped_worker(self):
        for tool in ("Edit", "Write", "MultiEdit"):
            with self.subTest(tool=tool):
                dec, reason = self.run_hook({
                    "tool_name": tool,
                    "tool_input": {"file_path": os.path.join(self.main, "README.md")},
                    "cwd": self.wt,
                    "transcript_path": self.worker_transcript,
                })
                self.assertEqual(dec, "deny")
                self.assertIn("fleet main checkout", reason)

    def test_same_edit_in_linked_worktree_is_allowed(self):
        for tool in ("Edit", "Write"):
            with self.subTest(tool=tool):
                dec, reason = self.run_hook({
                    "tool_name": tool,
                    "tool_input": {"file_path": os.path.join(self.wt, "README.md")},
                    "cwd": self.wt,
                    "transcript_path": self.worker_transcript,
                })
                self.assertIsNone(dec, reason)

    def test_write_to_gitignored_path_in_main_clone_is_allowed(self):
        for rel in ("fileServer/sales/mockup.png", "fileServer/sales/nested/report.md", "debug.local.log"):
            with self.subTest(rel=rel):
                dec, reason = self.run_hook({
                    "tool_name": "Write",
                    "tool_input": {"file_path": os.path.join(self.main, rel)},
                    "cwd": self.wt,
                    "transcript_path": self.worker_transcript,
                })
                self.assertIsNone(dec, reason)

    def test_write_to_git_metadata_in_main_clone_is_denied(self):
        dec, reason = self.run_hook({
            "tool_name": "Write",
            "tool_input": {"file_path": os.path.join(self.main, ".git", "config")},
            "cwd": self.wt,
            "transcript_path": self.worker_transcript,
        })
        self.assertEqual(dec, "deny")
        self.assertIn("fleet main checkout", reason)

    def test_mutating_git_commands_in_main_clone_denied(self):
        cmds = [
            "git commit -m test",
            "git checkout -b bad",
            "git switch -c bad",
            "git merge origin/main",
            "git rebase origin/main",
            "git reset --hard HEAD",
            "git apply patch.diff",
            "git am patch.mbox",
            f"git -C {self.main} commit -m test",
            f"git --work-tree={self.main} --git-dir={self.main}/.git reset --hard",
            f"GIT_DIR={self.main}/.git git commit -m test",
            f"cd {self.main} && git checkout main",
        ]
        for cmd in cmds:
            with self.subTest(cmd=cmd):
                dec, reason = self.run_hook({
                    "tool_name": "Bash",
                    "tool_input": {"command": cmd},
                    "cwd": self.wt if self.main in cmd else self.main,
                    "transcript_path": self.worker_transcript,
                })
                self.assertEqual(dec, "deny", f"expected deny for: {cmd}")
                self.assertIn("fleet main checkout", reason)

    def test_read_only_git_commands_in_main_clone_allowed(self):
        for cmd in ("git status", "git log -n 1", "git diff", f"git -C {self.main} rev-parse HEAD"):
            with self.subTest(cmd=cmd):
                dec, reason = self.run_hook({
                    "tool_name": "Bash",
                    "tool_input": {"command": cmd},
                    "cwd": self.main,
                    "transcript_path": self.worker_transcript,
                })
                self.assertIsNone(dec, reason)

    def test_mutating_git_commands_in_linked_worktree_allowed(self):
        for cmd in ("git commit -m ok", "git switch -c feat/ok", "git rebase origin/main", f"git -C {self.wt} reset --soft HEAD"):
            with self.subTest(cmd=cmd):
                dec, reason = self.run_hook({
                    "tool_name": "Bash",
                    "tool_input": {"command": cmd},
                    "cwd": self.wt,
                    "transcript_path": self.worker_transcript,
                })
                self.assertIsNone(dec, reason)

    def test_shell_redirect_in_main_clone_denied_unless_gitignored(self):
        dec, reason = self.run_hook({
            "tool_name": "Bash",
            "tool_input": {"command": f"echo dirty > {self.main}/README.md"},
            "cwd": self.wt,
            "transcript_path": self.worker_transcript,
        })
        self.assertEqual(dec, "deny")
        self.assertIn("fleet main checkout", reason)

        dec2, reason2 = self.run_hook({
            "tool_name": "Bash",
            "tool_input": {"command": f"echo ok > {self.main}/fileServer/sales/out.txt"},
            "cwd": self.wt,
            "transcript_path": self.worker_transcript,
        })
        self.assertIsNone(dec2, reason2)

    def test_unstamped_session_allowed_in_main_clone(self):
        dec, reason = self.run_hook({
            "tool_name": "Edit",
            "tool_input": {"file_path": os.path.join(self.main, "README.md")},
            "cwd": self.main,
            "transcript_path": self.coord_transcript,
        })
        self.assertIsNone(dec, reason)

        dec2, reason2 = self.run_hook({
            "tool_name": "Bash",
            "tool_input": {"command": "git commit -m owner"},
            "cwd": self.main,
            "transcript_path": self.coord_transcript,
        })
        self.assertIsNone(dec2, reason2)


if __name__ == "__main__":
    unittest.main()
