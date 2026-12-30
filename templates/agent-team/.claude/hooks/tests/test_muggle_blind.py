"""A muggle worker cannot see the code (#2878).

The muggle walks the product as a person who never saw the repo. guard-bash.py holds it to its scratch folder:
no read, search or write outside it, and no program that can fetch code (`gh`, `git`, `curl`, `ssh` and anything
else off its short list). Each test drives the real hook the way Claude Code does, with a brief stamped
`Worker role: muggle` or with the `MUGGLE_SCRATCH` value the scratch folder's hook entry sets.
Run: python3 -m unittest discover -s templates/agent-team/.claude/hooks/tests -p 'test_muggle_blind.py'
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
GUARD = os.path.join(HERE, os.pardir, "guard-bash.py")
REPO = os.path.abspath(os.path.join(HERE, *[os.pardir] * 5))
SOURCE = os.path.join(REPO, "script", "worker-startup.sh")
ORCA_PREAMBLE = "Please carry out this task.\n\nYou are a dispatched worker.\n=== TASK ===\n"


class MuggleCase(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="muggle-blind-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.scratch = os.path.join(self.tmp, "scratch")
        os.makedirs(os.path.join(self.scratch, "shots"))
        self.home = os.path.join(self.tmp, "home")
        os.makedirs(os.path.join(self.home, ".claude", "agents"))
        self.role_file = os.path.join(self.home, ".claude", "agents", "muggle.md")
        with open(self.role_file, "w") as f:
            f.write("You are a muggle.\n")
        with open(os.path.join(self.scratch, "notes.md"), "w") as f:
            f.write("my notes\n")

    def transcript(self, role):
        path = os.path.join(self.tmp, f"{role}.jsonl")
        brief = f"{ORCA_PREAMBLE}Worker role: {role}\nWalk the booking screen.\n"
        with open(path, "w") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": brief}}) + "\n")
        return path

    def hook(self, tool, tool_input, role="muggle", env_scratch=None, cwd=None):
        env = {k: v for k, v in os.environ.items() if k not in ("MUGGLE_SCRATCH", "CLAUDE_PROJECT_DIR", "GUARD_CONFIG")}
        env["HOME"] = self.home
        env["CLAUDE_PROJECT_DIR"] = self.scratch
        if env_scratch:
            env["MUGGLE_SCRATCH"] = env_scratch
        data = {"tool_name": tool, "tool_input": tool_input, "cwd": cwd or self.scratch,
                "transcript_path": self.transcript(role)}
        proc = subprocess.run([sys.executable, GUARD], input=json.dumps(data), capture_output=True, text=True, env=env)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        if not proc.stdout.strip():
            return ""
        out = json.loads(proc.stdout)["hookSpecificOutput"]
        self.assertEqual(out["permissionDecision"], "deny", out)
        return out["permissionDecisionReason"]

    def bash(self, command, **kw):
        return self.hook("Bash", {"command": command}, **kw)

    def assertDenied(self, reason, *words):
        self.assertTrue(reason, "the hook let it through")
        for word in words:
            self.assertIn(word, reason)


class ReadsStayInScratch(MuggleCase):
    def test_reading_a_repo_source_file_is_denied(self):
        self.assertTrue(os.path.isfile(SOURCE))
        self.assertDenied(self.hook("Read", {"file_path": SOURCE}), "muggle", "scratch folder")

    def test_reading_inside_the_scratch_folder_is_allowed(self):
        self.assertEqual(self.hook("Read", {"file_path": os.path.join(self.scratch, "notes.md")}), "")
        self.assertEqual(self.hook("Read", {"file_path": os.path.join(self.scratch, "shots", "before.png")}), "")

    def test_its_own_role_file_is_the_one_read_allowed_outside(self):
        self.assertEqual(self.hook("Read", {"file_path": self.role_file}), "")
        other = os.path.join(self.home, ".claude", "agents", "qa-sdet.md")
        self.assertDenied(self.hook("Read", {"file_path": other}))

    def test_a_dot_dot_path_out_of_scratch_is_denied(self):
        self.assertDenied(self.hook("Read", {"file_path": os.path.join(self.scratch, "..", "home", "x")}))

    def test_a_link_out_of_scratch_is_denied(self):
        os.symlink(REPO, os.path.join(self.scratch, "code"))
        self.assertDenied(self.hook("Read", {"file_path": os.path.join(self.scratch, "code", "install.sh")}))

    def test_search_tools_are_held_to_scratch(self):
        self.assertDenied(self.hook("Grep", {"pattern": "def main", "path": REPO}))
        self.assertDenied(self.hook("Glob", {"pattern": "**/*.py", "path": REPO}))
        self.assertDenied(self.hook("Glob", {"pattern": REPO + "/**/*.py"}))
        self.assertDenied(self.hook("Glob", {"pattern": "../**/*.py"}))
        self.assertDenied(self.hook("Grep", {"pattern": "x"}, cwd=REPO))
        self.assertEqual(self.hook("Grep", {"pattern": "notes"}), "")
        self.assertEqual(self.hook("Glob", {"pattern": "shots/*.png", "path": self.scratch}), "")

    def test_writes_stay_in_scratch_and_off_its_own_hook_settings(self):
        self.assertEqual(self.hook("Write", {"file_path": os.path.join(self.scratch, "finding-1.md")}), "")
        self.assertDenied(self.hook("Write", {"file_path": os.path.join(REPO, "x.md")}))
        self.assertDenied(self.hook("Edit", {"file_path": os.path.join(self.scratch, ".claude", "settings.json")}))

    def test_tools_that_reach_outside_are_denied(self):
        for tool in ("WebFetch", "WebSearch", "Agent", "Task", "mcp__github__get_file_contents", "SomeNewTool"):
            with self.subTest(tool=tool):
                self.assertDenied(self.hook(tool, {"url": "https://example.com"}))
        self.assertEqual(self.hook("TodoWrite", {"todos": []}), "")
        self.assertEqual(self.hook("Skill", {"skill": "orca-emulator"}), "")
        self.assertDenied(self.hook("Skill", {"skill": "code-review"}))

    def test_muggle_skills_allow_unslop_and_deny_unlisted_names(self):
        for skill in ("agent-browser", "orca-emulator", "orca-emulator-android", "unslop"):
            with self.subTest(allowed=skill):
                self.assertEqual(self.hook("Skill", {"skill": skill}), "")
        expected_list = "A muggle loads only these skills: agent-browser, orca-emulator, orca-emulator-android, unslop."
        for skill in ("code-review", "unslop-extra", "my-unslop", "orca-cli", ""):
            with self.subTest(denied=skill):
                self.assertDenied(self.hook("Skill", {"skill": skill}), expected_list)

    def test_a_missing_path_is_denied(self):
        self.assertDenied(self.hook("Read", {}))


class CodeFetchingProgramsAreDenied(MuggleCase):
    def test_gh_git_curl_and_ssh_are_denied_by_name(self):
        for command in ("gh pr diff 12", "git log -1", "git -C /tmp status", "curl -s https://example.com/app.js",
                        "ssh mini6 cat install.sh", "ls && git status", "ls; gh issue view 1", "ls | ssh host",
                        "/usr/bin/git status", "command git status", "env git status"):
            with self.subTest(command=command):
                self.assertDenied(self.bash(command), "muggle")
        for name in ("gh", "git", "curl", "ssh"):
            self.assertIn(f"`{name}`", self.bash(f"{name} --version"))

    def test_any_program_off_the_list_is_denied(self):
        for command in ("cat notes.md", "python3 -c 'print(1)'", "bash -c ls", "rg main", "find . -name x",
                        "xargs ls", "open .", "cp notes.md x", "sh x.sh", "node x.js", "scp a b", "wget x",
                        "FOO=1 ls", "sudo ls"):
            with self.subTest(command=command):
                self.assertDenied(self.bash(command))

    def test_shell_tricks_fail_closed(self):
        for command in ("ls $(git status)", "ls `git status`", "ls $HOME", "ls > x", "ls < x", "ls & git status",
                        "ls\ngit status", "(git status)", "ls 'unclosed", "ls {a,/etc}", ""):
            with self.subTest(command=command):
                self.assertDenied(self.bash(command))

    def test_file_commands_stay_in_scratch(self):
        self.assertEqual(self.bash("ls"), "")
        self.assertEqual(self.bash("ls -la shots"), "")
        self.assertEqual(self.bash("mkdir -p shots/booking && ls shots"), "")
        self.assertEqual(self.bash("sleep 2"), "")
        for command in (f"ls {REPO}", "ls ..", "ls ~/dotfiles", "ls shots/../..", "mkdir /tmp/x", "ls ~"):
            with self.subTest(command=command):
                self.assertDenied(self.bash(command), "scratch folder")
        self.assertDenied(self.bash("ls", cwd=REPO), "scratch folder")

    def test_light_and_dark_mode_are_the_only_display_settings(self):
        udid = "0A1B2C3D-1111-2222-3333-444455556666"
        for command in (f"xcrun simctl ui {udid} appearance dark", f"xcrun simctl ui {udid} appearance light",
                        "xcrun simctl ui booted appearance dark"):
            with self.subTest(command=command):
                self.assertEqual(self.bash(command), "")
        for command in (f"xcrun simctl ui {udid} increase_contrast enabled", f"xcrun simctl ui {udid} content_size large",
                        f"xcrun simctl ui {udid} appearance", f"xcrun simctl ui {udid} appearance sepia",
                        f"xcrun simctl ui {udid} appearance dark light", f"xcrun simctl ui {udid} appearance dark --set x",
                        "xcrun simctl ui --set appearance dark", "xcrun simctl --set x ui booted appearance dark",
                        f"xcrun simctl boot {udid}", f"xcrun simctl boot {udid} a b", f"xcrun simctl spawn {udid} appearance dark",
                        f"xcrun simctl ui {udid} appearance dark && git status",
                        f"xcrun simctl ui {udid} appearance dark > x", f"xcrun simctl ui {udid} appearance $MODE"):
            with self.subTest(command=command):
                self.assertDenied(self.bash(command))

    def test_an_orca_screenshot_is_saved_in_scratch_only(self):
        shot = os.path.join(self.scratch, "shots", "dark.png")
        for command in (f"orca emulator screenshot {shot}", "orca emulator screenshot shots/dark.png --json",
                        f"orca emulator screenshot --output={shot}", f"orca emulator screenshot --output {shot}"):
            with self.subTest(command=command):
                self.assertEqual(self.bash(command), "")
        os.symlink(self.home, os.path.join(self.scratch, "shots", "out"))
        for command in ("orca emulator screenshot /tmp/outside.png", "orca emulator screenshot ../outside.png",
                        "orca emulator screenshot ~/outside.png", "orca emulator screenshot --output=/tmp/outside.png",
                        "orca emulator screenshot --output /tmp/outside.png", "orca emulator screenshot -o/tmp/outside.png",
                        "orca emulator screenshot shots/out/outside.png", "orca emulator screenshot > x.png"):
            with self.subTest(command=command):
                self.assertDenied(self.bash(command))

    def test_the_device_and_report_commands_it_needs_are_allowed(self):
        shot = os.path.join(self.scratch, "shots", "before.png")
        for command in ("orca emulator list --json", "orca emulator tap 0.5 0.8", "orca emulator type 'QA-王小明'",
                        """orca emulator gesture '[{"type":"begin","x":0.5,"y":0.5}]'""",
                        "orca emulator ax --json", "orca skills get orca-emulator",
                        "orca emulator wait", "orca emulator wait --label 'Next'",
                        "orca emulator key return", "orca emulator key --device booted Tab",
                        f"orca emulator tap 0.5 0.8 && orca emulator wait --label 'Next' && orca emulator screenshot {shot}",
                        "orca emulator tap 0.5 0.8 && orca emulator key return && orca emulator screenshot shots/after.png",
                        f"xcrun simctl io booted screenshot {shot}", "adb shell screencap -p /sdcard/before.png",
                        "adb -s emulator-5554 pull /sdcard/before.png shots/before.png",
                        "orca orchestration check --terminal term_1",
                        "orca orchestration send --from term_1 --type worker_done --subject done --body-file report.md",
                        "agent-browser --session d1-walk open https://staging.example.com",
                        f"agent-browser --session d1-walk screenshot {shot}", "agent-browser snapshot"):
            with self.subTest(command=command):
                self.assertEqual(self.bash(command), "")

    def test_shell_syntax_deny_hint_allows_and_chaining(self):
        reason = self.bash("ls > out.txt")
        self.assertDenied(reason, "&&")
        self.assertNotIn("Run one plain command", reason)

    def test_driver_commands_that_read_code_or_run_a_shell_are_denied(self):
        for command in ("orca exec --command 'cat install.sh'", "orca eval 'document.title'",
                        "orca terminal send --terminal t --text 'git log'", "orca terminal create --command ls",
                        "orca worktree list", "orca file read x", "orca orchestration worker-start --spec x",
                        f"orca goto --url file://{SOURCE}", f"agent-browser open file://{SOURCE}",
                        "agent-browser open view-source:https://staging.example.com", "agent-browser eval 'fetch(1)'",
                        "agent-browser --session d1 eval 1", "agent-browser read https://github.com/a/b",
                        f"agent-browser upload @e1 {SOURCE}", "orca emulator exec --command 'cat /etc/hosts'",
                        "orca emulator install /tmp/app.ipa", "orca emulator launch com.example.app",
                        "orca emulator openurl https://example.com", "orca emulator logs",
                        "orca emulator tap 0.5 0.8 && orca emulator exec --command id",
                        "orca emulator wait > out.txt", "orca emulator key return < notes.md",
                        "orca emulator wait && cat notes.md", "orca emulator wait && git status",
                        "orca emulator tap 0.5 0.8 && orca emulator wait && orca emulator screenshot /tmp/outside.png",
                        "orca snapshot --json", f"xcrun simctl io booted screenshot {REPO}/x.png",
                        "xcrun simctl launch booted com.example.app", "adb shell cat /sdcard/x",
                        "adb push notes.md /sdcard/x", f"adb pull /sdcard/x.png {REPO}/x.png",
                        "adb pull /data/app/base.apk x.apk",
                        f"orca orchestration send --body-file {SOURCE}", "orca skills get orca-cli",
                        "orca skills get unslop-extra"):
            with self.subTest(command=command):
                self.assertDenied(self.bash(command))


class WhoIsAMuggle(MuggleCase):
    def test_the_scratch_hook_entry_alone_makes_the_session_a_muggle(self):
        self.assertDenied(self.hook("Read", {"file_path": SOURCE}, role="qa-sdet", env_scratch=self.scratch))
        self.assertDenied(self.bash("git status", role="qa-sdet", env_scratch=self.scratch), "`git`")
        self.assertEqual(self.hook("Read", {"file_path": os.path.join(self.scratch, "notes.md")},
                                   role="qa-sdet", env_scratch=self.scratch), "")

    def test_another_role_is_not_held_to_the_muggle_rules(self):
        self.assertEqual(self.hook("Read", {"file_path": SOURCE}, role="qa-sdet"), "")
        self.assertEqual(self.hook("Glob", {"pattern": "**/*.py", "path": REPO}, role="qa-sdet"), "")
        self.assertEqual(self.bash("git status", role="qa-sdet", cwd=REPO), "")

    def test_a_muggle_started_inside_a_repo_reads_nothing(self):
        os.makedirs(os.path.join(self.scratch, ".git"))
        self.assertDenied(self.hook("Read", {"file_path": os.path.join(self.scratch, "notes.md")}), "git")


if __name__ == "__main__":
    unittest.main()
