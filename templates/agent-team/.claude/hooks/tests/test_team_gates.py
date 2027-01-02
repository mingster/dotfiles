"""Tests for the team gates in .claude/hooks/guard-bash.py and the compact reminder (#6936).

1. Role file gate: commit, push and PR create that touch .claude/agents, docs/agents or
   .claude/model-routing.md need an `Owner-approved:` trailer.
2. Grill gate: a fullstack-dev start is denied only for a money rule or price issue with no grill record.
3. Owning lead: worker-start on another host needs `--from <lead handle>`.
4. SessionStart:compact prints a checklist.

Run from the repo root: python3 -m unittest discover -s .claude/hooks/tests
`gh` is faked with a script on PATH and git runs in a throwaway repo, so nothing touches the network.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import importlib.util

from tmpdir_leak import setUpModule, tearDownModule

HOOKS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK = os.path.join(HOOKS, "guard-bash.py")
SETTINGS = os.path.join(os.path.dirname(HOOKS), "settings.json")
TRAILER = "\n\nOwner-approved: mingster 2026-11-04"


def sh(cwd, *cmd):
    subprocess.run(cmd, cwd=cwd, check=True, capture_output=True, text=True)


class Gate(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="gate-home-")
        self.addCleanup(shutil.rmtree, self.home, ignore_errors=True)
        self.bin = os.path.join(self.home, "bin")
        os.makedirs(self.bin)
        self.issue = {"labels": [], "body": "", "comments": []}
        self.gh_fails = False
        self.gh_raw = None
        self.gh_log = os.path.join(self.home, "gh.log")

    def reserve(self, kind="money rule"):
        self.issue["body"] = f"Owner-reserved: {kind}\n"

    def gh_calls(self):
        try:
            with open(self.gh_log) as f:
                return f.read().splitlines()
        except FileNotFoundError:
            return []

    def fake_gh(self):
        path = os.path.join(self.bin, "gh")
        record = f'echo "$@" >> {self.gh_log}\n'
        by_number = getattr(self, "by_number", None)
        with open(path, "w") as f:
            if by_number is not None:
                folder = os.path.join(self.home, "issues")
                os.makedirs(folder, exist_ok=True)
                for num, issue in by_number.items():
                    with open(os.path.join(folder, f"{num}.json"), "w") as out:
                        json.dump(issue, out)
                f.write(
                    "#!/bin/sh\n"
                    + record
                    + "num=\n"
                    + 'for a in "$@"; do\n'
                    + '  case "$a" in\n'
                    + "    ''|*[!0-9]*) ;;\n"
                    + "    *) num=$a ;;\n"
                    + "  esac\n"
                    + "done\n"
                    + f'if [ -n "$num" ] && [ -f {folder}/$num.json ]; then\n'
                    + f"  cat {folder}/$num.json\n"
                    + "  exit 0\n"
                    + "fi\n"
                    + "exit 1\n"
                )
            elif self.gh_raw is not None:
                f.write("#!/bin/sh\n" + record + "cat <<'JSON'\n" + self.gh_raw + "\nJSON\n")
            elif self.gh_fails:
                f.write("#!/bin/sh\n" + record + "exit 1\n")
            else:
                f.write("#!/bin/sh\n" + record + "cat <<'JSON'\n" + json.dumps(self.issue) + "\nJSON\n")
        os.chmod(path, 0o755)

    def grill_comment(self, who="coordinator", login="mingster", association="OWNER", date="2026-11-14", body=None):
        self.issue["comments"] = [{
            "body": body if body is not None else f"Grill approved: {who} {date}",
            "author": {"login": login},
            "authorAssociation": association,
        }]

    def bash(self, command, cwd=None):
        self.fake_gh()
        env = dict(os.environ, HOME=self.home, PATH=self.bin + os.pathsep + os.environ["PATH"])
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": cwd or self.home}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True,
                             capture_output=True, env=env, cwd=cwd or self.home, timeout=30)
        self.assertEqual(out.returncode, 0, out.stderr)
        if not out.stdout.strip():
            return None
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"]

    def assertDenied(self, command, needle, cwd=None):
        reason = self.bash(command, cwd)
        self.assertIsNotNone(reason, f"expected deny: {command}")
        self.assertIn(needle, reason)

    def assertAllowed(self, command, cwd=None):
        self.assertIsNone(self.bash(command, cwd), f"expected allow: {command}")


class SettledRecipientGate(Gate):
    def fake_orca(self, workers):
        with open(os.path.join(self.bin, "orca"), "w") as f:
            f.write("#!/bin/sh\ncat <<'JSON'\n" + json.dumps({"ok": True, "result": {"workers": workers}}) + "\nJSON\n")
        os.chmod(os.path.join(self.bin, "orca"), 0o755)

    def row(self, state, terminal_state, terminal="term_w"):
        return {"state": state, "terminalState": terminal_state, "terminal": terminal, "dispatchId": "ctx_w"}

    def test_settled_worker_denied_in_every_target_form(self):
        os.makedirs(self.bin, exist_ok=True)
        self.fake_orca([self.row("succeeded", "released")])
        for target in ("term_w", "dispatch:ctx_w", "ctx_w"):
            self.assertDenied(f"orca orchestration send --to {target} --subject s --body b", "fresh dispatch")
            self.assertDenied(f"script/orca-reply.sh --to {target} --subject s --body b", "fresh dispatch")

    def test_live_worker_allowed_in_every_target_form(self):
        os.makedirs(self.bin, exist_ok=True)
        self.fake_orca([self.row("ready", "active")])
        for target in ("term_w", "dispatch:ctx_w", "ctx_w"):
            self.assertAllowed(f"orca orchestration send --to {target} --subject s --body b")
            self.assertAllowed(f"script/orca-reply.sh --to {target} --subject s --body b")

    def test_send_to_settled_worker_denied(self):
        os.makedirs(self.bin, exist_ok=True)
        self.fake_orca([self.row("succeeded", "released")])
        self.assertDenied("orca orchestration send --to term_w --subject s --body b", "fresh dispatch")

    def test_orca_reply_to_settled_worker_denied(self):
        self.fake_orca([self.row("failed", "active")])
        self.assertDenied("script/orca-reply.sh --to term_w --subject s --body b", "fresh dispatch")

    def test_send_to_live_worker_allowed(self):
        self.fake_orca([self.row("ready", "active")])
        self.assertAllowed("orca orchestration send --to term_w --subject s --body b")

    def test_send_to_unknown_terminal_allowed(self):
        self.fake_orca([self.row("succeeded", "released", "term_other")])
        self.assertAllowed("orca orchestration send --to term_w --subject s --body b")


class RoleFileGate(Gate):
    def setUp(self):
        super().setUp()
        origin = os.path.join(self.home, "origin.git")
        self.repo = os.path.join(self.home, "repo")
        sh(self.home, "git", "init", "-q", "--bare", "-b", "main", origin)
        sh(self.home, "git", "clone", "-q", origin, self.repo)
        for k, v in (("user.email", "t@example.com"), ("user.name", "t"), ("commit.gpgsign", "false")):
            sh(self.repo, "git", "config", k, v)
        self.write(".claude/agents/elon.md", "v1\n")
        self.write("web/app.ts", "v1\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "base")
        sh(self.repo, "git", "push", "-q", "origin", "HEAD:main")
        sh(self.repo, "git", "fetch", "-q", "origin")
        sh(self.repo, "git", "checkout", "-q", "-b", "work")

    def write(self, rel, text):
        path = os.path.join(self.repo, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def commit_real(self, rel, message):
        self.write(rel, message + "\n")
        sh(self.repo, "git", "add", rel)
        sh(self.repo, "git", "commit", "-q", "-m", message)

    def test_commit_staged_guard_logic_denied(self):
        self.write(".claude/hooks/guard-bash.py", "v2\n")
        sh(self.repo, "git", "add", "-A")
        self.assertDenied('git commit -m "tweak guard"', "Owner-approved:", self.repo)

    def test_commit_role_files_allowed_without_trailer(self):
        for rel in (
            ".claude/agents/elon.md",
            ".claude/model-routing.md",
            "AGENTS.md",
            "docs/agents/team.md",
            "docs/agents/team-facts.md",
            "templates/agent-team/docs/agents/team.md",
            "templates/agent-team/.claude/agents/elon.md",
        ):
            with self.subTest(rel=rel):
                sh(self.repo, "git", "reset", "-q", "--hard", "HEAD")
                self.write(rel, "x\n")
                sh(self.repo, "git", "add", "-A")
                with mock.patch.dict(os.environ, {"AGENT_TEAM_SYNC": "1"}):
                    self.assertAllowed('git commit -m "tweak role"', self.repo)

    def test_commit_intent_and_hook_paths_denied_without_trailer(self):
        for rel in (
            "docs/intent/a/intent.md",
            "script/lib/protected-paths.sh",
            "templates/agent-team/.claude/hooks/guard-bash.py",
        ):
            with self.subTest(rel=rel):
                sh(self.repo, "git", "reset", "-q", "--hard", "HEAD")
                self.write(rel, "x\n")
                sh(self.repo, "git", "add", "-A")
                self.assertDenied('git commit -m "tweak guard"', "Owner-approved:", self.repo)

    def test_commit_with_trailer_allowed(self):
        self.write("docs/agents/team-facts.md", "x\n")
        sh(self.repo, "git", "add", "-A")
        self.assertAllowed(f'git commit -m "tweak team-facts" -m "{TRAILER.strip()}"', self.repo)

    def test_commit_protected_docs_and_template_paths_denied_without_trailer(self):
        for rel in (
            "templates/agent-team/.claude/hooks/guard-config.json",
            "script/lib/protected-paths.sh",
        ):
            with self.subTest(rel=rel):
                sh(self.repo, "git", "reset", "-q", "--hard", "HEAD")
                self.write(rel, "x\n")
                sh(self.repo, "git", "add", "-A")
                self.assertDenied('git commit -m "tweak protected"', "Owner-approved:", self.repo)
                self.assertAllowed(f'git commit -m "tweak protected" -m "{TRAILER.strip()}"', self.repo)

    def test_commit_unprotected_docs_agents_files_allowed_without_trailer(self):
        for rel in (
            "docs/agents/learned.md",
            "docs/agents/experiences/gotcha.md",
            "docs/other.md",
        ):
            with self.subTest(rel=rel):
                sh(self.repo, "git", "reset", "-q", "--hard", "HEAD")
                self.write(rel, "x\n")
                sh(self.repo, "git", "add", "-A")
                self.assertAllowed('git commit -m "tweak unprotected"', self.repo)

    def test_commit_ship_protected_paths_need_trailer(self):
        for rel in (
            ".claude/hooks/x",
            ".claude/settings.json",
            "docs/intent/a/intent.md",
            "foo.rules",
            "bin/owner-approve.sh",
            "templates/agent-team/.claude/settings.json",
        ):
            with self.subTest(rel=rel):
                sh(self.repo, "git", "reset", "-q", "--hard", "HEAD")
                self.write(rel, "x\n")
                sh(self.repo, "git", "add", "-A")
                self.assertDenied('git commit -m "tweak protected"', "Owner-approved:", self.repo)
                # AGENT_TEAM_SYNC=1 keeps the adopted project template gate out of the way.
                with mock.patch.dict(os.environ, {"AGENT_TEAM_SYNC": "1"}):
                    self.assertAllowed(f'git commit -m "tweak protected" -m "{TRAILER.strip()}"', self.repo)

    def merge_main_with_team_md(self):
        """origin/main gains docs/agents/team.md; work branches off the base, adopts the project, then merges main."""
        sh(self.repo, "git", "checkout", "-q", "-b", "tmp", "HEAD")
        self.write("docs/agents/team.md", "main copy\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "main team.md")
        sh(self.repo, "git", "push", "-q", "origin", "HEAD:main")
        sh(self.repo, "git", "fetch", "-q", "origin")
        sh(self.repo, "git", "checkout", "-q", "work")
        self.write(".claude/settings.json", "{}\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "own work")
        sh(self.repo, "git", "merge", "-q", "--no-commit", "--no-ff", "origin/main")

    def test_merge_commit_bringing_mains_team_md_allowed(self):
        self.merge_main_with_team_md()
        self.assertAllowed('git commit -m "merge main"', self.repo)

    def test_merge_commit_with_edited_team_md_still_denied(self):
        self.merge_main_with_team_md()
        self.write("docs/agents/team.md", "my edit\n")
        sh(self.repo, "git", "add", "-A")
        self.assertDenied('git commit -m "merge main"', "template managed", self.repo)

    def test_commit_with_heredoc_trailer_allowed(self):
        self.write(".claude/model-routing.md", "x\n")
        sh(self.repo, "git", "add", "-A")
        cmd = 'git commit -m "$(cat <<\'EOF\'\ntweak routing\n\nOwner-approved: mingster 2026-11-04\nEOF\n)"'
        self.assertAllowed(cmd, self.repo)

    def test_commit_other_files_allowed(self):
        self.write("web/app.ts", "v2\n")
        sh(self.repo, "git", "add", "-A")
        self.assertAllowed('git commit -m "app"', self.repo)

    def test_commit_all_flag_sees_unstaged_role_file(self):
        self.commit_real(".claude/hooks/x", "add hook" + TRAILER)
        self.write(".claude/hooks/x", "v2\n")
        self.assertDenied('git commit -am "tweak elon"', "Owner-approved:", self.repo)

    def test_push_with_untrailered_role_commit_denied(self):
        self.commit_real(".claude/hooks/x", "tweak hook")
        self.assertDenied("git push origin work", "Owner-approved:", self.repo)

    def test_push_with_untrailered_role_commit_allowed(self):
        self.commit_real(".claude/agents/elon.md", "tweak elon")
        self.assertAllowed("git push origin work", self.repo)

    def test_push_with_trailer_allowed(self):
        self.commit_real(".claude/hooks/x", "tweak hook" + TRAILER)
        self.assertAllowed("git push origin work", self.repo)

    def test_push_without_role_files_allowed(self):
        self.commit_real("web/app.ts", "app")
        self.assertAllowed("git push origin work", self.repo)

    def test_pr_create_with_untrailered_role_commit_denied(self):
        self.commit_real(".claude/hooks/x", "tweak hook")
        self.assertDenied('gh pr create --title "x" --body "y"', "Owner-approved:", self.repo)

    def test_pr_create_with_untrailered_routing_commit_allowed(self):
        self.commit_real(".claude/model-routing.md", "tweak routing")
        self.assertAllowed('gh pr create --title "x" --body "y"', self.repo)

    def test_pr_create_with_trailer_allowed(self):
        self.commit_real(".claude/hooks/x", "tweak hook" + TRAILER)
        self.assertAllowed('gh pr create --title "x" --body "y"', self.repo)

    def stage(self, rel):
        self.write(rel, "v2\n")
        sh(self.repo, "git", "add", "-A")

    def start_merge_from_main(self, rel, main_text, work_text=None):
        """work branch (adopted project marker + own app change) merging a main that changed `rel`."""
        self.write(".claude/hooks/guard-config.json", "{}\n")
        self.write("web/app.ts", "work\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "work")
        sh(self.repo, "git", "checkout", "-q", "main")
        self.write(rel, main_text)
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "main sync")
        sh(self.repo, "git", "checkout", "-q", "work")
        sh(self.repo, "git", "merge", "-q", "--no-commit", "--no-ff", "main")
        if work_text is not None:
            self.write(rel, work_text)
            sh(self.repo, "git", "add", "-A")

    def test_merge_commit_with_template_file_unchanged_from_main_allowed(self):
        self.start_merge_from_main(".claude/agents/elon.md", "from main\n")
        self.assertAllowed('git commit -m "Merge main"', self.repo)

    def test_merge_commit_with_unchanged_docs_template_file_allowed(self):
        self.start_merge_from_main("docs/agents/team.md", "from main\n")
        self.assertAllowed('git commit -m "Merge main"', self.repo)

    def test_merge_commit_with_edited_template_file_denied(self):
        self.start_merge_from_main(".claude/agents/elon.md", "from main\n", work_text="my edit\n")
        reason = self.bash('git commit -m "Merge main"', self.repo)
        self.assertIsNotNone(reason)
        self.assertIn(".claude/agents/elon.md", reason)

    def test_merge_commit_all_with_unstaged_template_edit_denied(self):
        for flag in ("-am", "--all -m"):
            with self.subTest(flag=flag):
                self.setUp()
                self.start_merge_from_main(".claude/agents/elon.md", "from main\n")
                self.write(".claude/agents/elon.md", "my edit\n")
                self.assertDenied(f'git commit {flag} "Merge main"', "template managed", self.repo)

    def start_merge_deleting(self, rel):
        """main adds then deletes `rel`; the work branch merges the deletion with --no-commit."""
        self.write(".claude/hooks/guard-config.json", "{}\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "marker")
        sh(self.repo, "git", "checkout", "-q", "main")
        self.write(rel, "old\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "add")
        sh(self.repo, "git", "checkout", "-q", "work")
        sh(self.repo, "git", "merge", "-q", "--no-edit", "main")
        sh(self.repo, "git", "checkout", "-q", "main")
        sh(self.repo, "git", "rm", "-q", rel)
        sh(self.repo, "git", "commit", "-q", "-m", "main deletes")
        sh(self.repo, "git", "checkout", "-q", "work")
        sh(self.repo, "git", "merge", "-q", "--no-commit", "--no-ff", "main")

    def test_merge_commit_bringing_a_main_deletion_of_a_template_file_allowed(self):
        self.start_merge_deleting("docs/agents/team.md")
        self.assertAllowed('git commit -m "Merge main"', self.repo)

    def test_merge_commit_that_re_adds_a_deleted_template_file_denied(self):
        self.start_merge_deleting("docs/agents/team.md")
        self.write("docs/agents/team.md", "different\n")
        sh(self.repo, "git", "add", "-A")
        self.assertDenied('git commit -m "Merge main"', "template managed", self.repo)

    def test_plain_commit_of_template_file_equal_to_origin_main_allowed_else_denied(self):
        self.write(".claude/hooks/guard-config.json", "{}\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "marker")
        self.write(".claude/agents/elon.md", "v3\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-q", "-m", "tmp")
        sh(self.repo, "git", "push", "-q", "origin", "HEAD:main")
        sh(self.repo, "git", "reset", "-q", "--hard", "HEAD~1")
        sh(self.repo, "git", "fetch", "-q", "origin")
        self.write(".claude/agents/elon.md", "v3\n")
        sh(self.repo, "git", "add", "-A")
        self.assertAllowed('git commit -m "same as main"', self.repo)
        sh(self.repo, "git", "reset", "-q", "--hard")
        self.write(".claude/agents/elon.md", "v4\n")
        sh(self.repo, "git", "add", "-A")
        self.assertDenied('git commit -m "differs"', "template managed", self.repo)

    def test_git_dash_c_checks_the_named_folder(self):
        self.stage(".claude/hooks/x")
        self.assertDenied(f'git -C {self.repo} commit -m "x"', "Owner-approved:", self.home)

    def test_git_dash_c_elsewhere_is_not_a_false_deny(self):
        other = os.path.join(self.home, "other")
        os.makedirs(other)
        sh(other, "git", "init", "-q")
        self.stage(".claude/agents/elon.md")
        self.assertAllowed('git -C ../other commit -m "x"', self.repo)

    def test_git_dir_and_work_tree_name_the_repo(self):
        self.stage(".claude/agents/elon.md")
        for form in (f"--git-dir {self.repo}/.git --work-tree {self.repo}",
                     f"--git-dir={self.repo}/.git --work-tree={self.repo}"):
            # #2023: --git-dir and --work-tree are outside the plain grammar, so the commit is refused.
            self.assertDenied(f'git {form} commit -m "x"', "the guard cannot read it with certainty", self.home)

    def test_commit_file_trailer_is_read(self):
        self.stage(".claude/hooks/x")
        self.write("msg.txt", "tweak" + TRAILER + "\n")
        self.write("bare.txt", "tweak\n")
        for flag in ("-F msg.txt", "--file msg.txt", "--file=msg.txt"):
            self.assertAllowed(f"git commit {flag}", self.repo)
        self.assertAllowed(f"git -C {self.repo} commit -F msg.txt", self.home)
        self.assertDenied("git commit -F bare.txt", "Owner-approved:", self.repo)

    def test_commit_file_fifo_does_not_hang(self):
        self.stage(".claude/hooks/x")
        os.mkfifo(os.path.join(self.repo, "fifo.txt"))
        self.assertDenied("git commit -F fifo.txt", "Owner-approved:", self.repo)


class GateBugDoesNotSkipGuards(unittest.TestCase):
    def test_team_gate_error_still_reaches_production_guards(self):
        spec = importlib.util.spec_from_file_location("guard_bash", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        def boom(*_):
            raise RuntimeError("bug in a team gate")

        mod.check_team_gates = boom
        reached = []
        mod.check_git_ssh = lambda args: reached.append("ssh")
        mod.check_command("git push origin main")
        self.assertEqual(reached, ["ssh"])


BRIEF_SECTIONS = (
    "\n## Acceptance\n- [ ] criterion\n"
    "## Out of scope\nunrelated files\n"
    "## Allowed files\nsrc/foo.sh\n\nGrill approved: fixture\n\n"
    "## Verify\nrun script/checks-local.sh\n"
    "## Finish\nwait for gh pr checks <n> --watch --fail-fast to pass, "
    "run orca worktree set --worktree active --workspace-status in-review, send worker_done\n"
)


class GrillGate(Gate):
    BUILD = (
        "~/dotfiles/script/worker-startup.sh --run r1 --title '#6936|fullstack-dev' --from term_abc --name n "
        "--spec - <<'EOF'\n"
        "Refs acme/project-a#6936. You are fullstack-dev." + BRIEF_SECTIONS + "EOF"
    )

    def test_ordinary_build_needs_no_grill_record(self):
        self.issue["comments"] = [{"body": "grill notes from architect-pm"}]
        self.assertAllowed(self.BUILD)

    def test_new_page_needs_no_grill_record(self):
        self.issue["body"] = "New UI page for the catalog.\nThe card shows the item name.\n"
        self.assertAllowed(self.BUILD)

    def test_money_marker_in_a_comment_does_not_classify(self):
        self.issue["comments"] = [{"body": "Owner-reserved: money rule"}]
        self.assertAllowed(self.BUILD)

    def test_build_worker_without_approval_denied(self):
        self.reserve()
        self.issue["comments"] = [{"body": "grill notes from architect-pm"}]
        self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_price_label_without_record_denied(self):
        self.issue["labels"] = [{"name": "price"}]
        self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_bold_owner_reserved_line_is_a_money_rule(self):
        for body in (
            "* **Owner-reserved:** money rule\n",
            "* **Owner-reserved**: money rule\n",
            "**Owner-reserved:** **prices**\n",
        ):
            with self.subTest(body=body):
                self.issue["body"] = body
                self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_denial_names_the_issue(self):
        self.reserve()
        self.assertDenied(self.BUILD, "#6936")

    def test_build_worker_with_approval_allowed(self):
        self.reserve()
        self.grill_comment(who="owner", date="2026-11-04")
        self.assertAllowed(self.BUILD)

    def test_coordinator_grill_record_allows_the_build(self):
        self.reserve("price")
        self.grill_comment()
        self.assertAllowed(self.BUILD)

    def test_elon_grill_record_allows_the_build(self):
        self.reserve()
        self.grill_comment(who="elon")
        self.assertAllowed(self.BUILD)

    def test_p0_label_exempt(self):
        self.reserve()
        self.issue["labels"] = [{"name": "P0"}]
        self.assertAllowed(self.BUILD)

    def test_retired_hotfix_and_mechanical_labels_do_not_exempt(self):
        for name in ("hotfix", "mechanical", "mechanical-lane"):
            self.reserve()
            self.issue["labels"] = [{"name": name}]
            self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_elon_take_over_exempt(self):
        self.reserve()
        self.issue["comments"] = [{
            "body": "Elon take over, decide and record.",
            "author": {"login": "mingster"},
            "authorAssociation": "OWNER",
        }]
        self.assertAllowed(self.BUILD)

    def test_elon_take_over_by_a_builder_does_not_exempt(self):
        self.reserve()
        self.issue["comments"] = [{
            "body": "Elon take over, decide and record.",
            "author": {"login": "builder-bot"},
            "authorAssociation": "CONTRIBUTOR",
        }]
        self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_elon_take_over_in_the_body_is_not_an_exemption(self):
        self.issue["body"] = 'Owner-reserved: money rule\nExempt: P0 and "Elon take over" (team.md).'
        self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_worktree_issue_selector_names_the_issue(self):
        self.reserve()
        cmd = (
            "~/dotfiles/script/worker-startup.sh --run r1 --worktree issue:4242 --from term_abc --spec - <<'EOF'\n"
            "You are fullstack-dev.\nEOF"
        )
        self.assertDenied(cmd, "#4242")

    def test_build_worker_without_issue_number_denied(self):
        cmd = (
            "~/dotfiles/script/worker-startup.sh --run r1 --from term_abc --spec - <<'EOF'\n"
            "You are fullstack-dev. Fix the thing.\nEOF"
        )
        self.assertDenied(cmd, "issue number")

    def test_review_worker_not_gated(self):
        cmd = (
            "~/dotfiles/script/worker-startup.sh --run r1 --from term_abc --spec - <<'EOF'\n"
            "Refs #6936. You are qa-sdet." + BRIEF_SECTIONS + "EOF"
        )
        self.assertAllowed(cmd)

    def test_unreadable_issue_denies_the_build(self):
        self.reserve()
        cases = (
            ("gh failure", None, True),
            ("null", "null", False),
            ("not json", "not-json", False),
            ("list", "[]", False),
        )
        for name, raw, fails in cases:
            with self.subTest(name=name):
                self.gh_fails = fails
                self.gh_raw = None if fails else raw
                self.assertDenied(self.BUILD, "could not be read")

    def test_money_vocabulary_needs_a_grill_record(self):
        cases = (
            ("label money", {"labels": [{"name": "money"}], "body": "", "title": "Catalog"}),
            ("label pricing", {"labels": [{"name": "pricing"}], "body": "", "title": "Catalog"}),
            ("label billing", {"labels": [{"name": "billing"}], "body": "", "title": "Catalog"}),
            ("refund fee", {"labels": [], "body": "There is a refund fee.\n", "title": "Catalog"}),
            ("stored value", {"labels": [], "body": "儲值 wallet top up\n", "title": "Catalog"}),
            ("payment flow", {"labels": [], "body": "The payment flow charges the card.\n", "title": "Catalog"}),
            ("plan price", {"labels": [], "body": "Show a plan price on the page.\n", "title": "Catalog"}),
            ("title payment", {"labels": [], "body": "A new page.\n", "title": "Add a payment flow"}),
            ("marker money", {"labels": [], "body": "Owner-reserved: money\n", "title": "Catalog"}),
            ("marker pricing", {"labels": [], "body": "Owner-reserved: pricing\n", "title": "Catalog"}),
            ("marker owner reserved price", {"labels": [], "body": "Owner reserved: price\n", "title": "Catalog"}),
            ("heading price", {"labels": [], "body": "## Owner-reserved: price\n", "title": "Catalog"}),
            ("fees suffix", {"labels": [], "body": "Owner-reserved: money rule (fees)\n", "title": "Catalog"}),
            ("label money rule", {"labels": [{"name": "money rule"}], "body": "", "title": "Catalog"}),
            ("label area billing", {"labels": [{"name": "area:billing"}], "body": "", "title": "Catalog"}),
            ("label pricing change", {"labels": [{"name": "pricing-change"}], "body": "", "title": "Catalog"}),
            ("label subscription", {"labels": [{"name": "subscription"}], "body": "", "title": "Catalog"}),
            ("monthly subscription", {"labels": [], "body": "monthly subscription\n", "title": "Catalog"}),
            ("raise the price", {"labels": [], "body": "Raise the price of the Pro plan\n", "title": "Catalog"}),
            ("title course price", {"labels": [], "body": "A catalog page.\n", "title": "Change the course price"}),
            ("wallet", {"labels": [], "body": "top up their wallet\n", "title": "Catalog"}),
            ("refunded", {"labels": [], "body": "refunded in full\n", "title": "Catalog"}),
            ("discount coupon", {"labels": [], "body": "discount coupon at checkout\n", "title": "Catalog"}),
            ("invoice", {"labels": [], "body": "Checkout charges the card and sends an invoice\n", "title": "Catalog"}),
            ("customers pay", {"labels": [], "body": "Customers pay by card.\n", "title": "Catalog"}),
            ("price in yen", {"labels": [], "body": "The card shows the price in yen.\n", "title": "Catalog"}),
            ("zh price", {"labels": [], "body": "價格\n", "title": "Catalog"}),
            ("zh price alt", {"labels": [], "body": "價錢\n", "title": "Catalog"}),
            ("zh pay", {"labels": [], "body": "付款\n", "title": "Catalog"}),
            ("zh refund", {"labels": [], "body": "退款\n", "title": "Catalog"}),
            ("zh stored value", {"labels": [], "body": "儲值\n", "title": "Catalog"}),
            ("zh subscription", {"labels": [], "body": "訂閱\n", "title": "Catalog"}),
            ("zh plan", {"labels": [], "body": "方案\n", "title": "Catalog"}),
            ("zh discount", {"labels": [], "body": "折扣\n", "title": "Catalog"}),
            ("zh offer", {"labels": [], "body": "優惠\n", "title": "Catalog"}),
            ("zh points", {"labels": [], "body": "點數\n", "title": "Catalog"}),
            ("zh payments", {"labels": [], "body": "金流\n", "title": "Catalog"}),
            ("zh invoice", {"labels": [], "body": "發票\n", "title": "Catalog"}),
            ("zh fee", {"labels": [], "body": "費用\n", "title": "Catalog"}),
        )
        for name, issue in cases:
            with self.subTest(name=name):
                issue["comments"] = []
                self.issue = issue
                self.assertDenied(self.BUILD, "coordinator's approval of the grill results")
                if name == "title payment":
                    self.assertIn("title", self.gh_calls()[-1])

    def test_round3_verdict_money_terms_need_a_grill_record(self):
        for body in (
            "Checkout charges the card",
            "Only paid members",
            "Raise the tuition",
            "what the course costs",
            "non-refundable deposit",
            "a discounted rate",
            "top up their balance",
            "sales tax on the order total",
            "weekly payout",
            "Gold membership tier at NT$300",
            "退費",
            "收費",
            "定價",
            "售價",
            "付費",
            "學費",
            "運費",
            "加值",
            "結帳",
            "金額",
            "費用",
            "收款",
            "價目",
        ):
            with self.subTest(body=body):
                self.issue = {"labels": [], "title": "Catalog", "body": body + "\n", "comments": []}
                self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_a_customer_message_is_not_a_money_issue(self):
        self.issue = {
            "labels": [],
            "title": "Catalog",
            "body": "Owner-reserved: customer message\n",
            "comments": [],
        }
        self.assertAllowed(self.BUILD)

    def two_issues(self, first, second):
        return (
            "~/dotfiles/script/worker-startup.sh --run r1 --from term_abc --spec - <<'EOF'\n"
            f"See #{first} for context. Refs acme/project-a#{second}. You are fullstack-dev."
            + BRIEF_SECTIONS + "EOF"
        )

    def test_a_later_money_issue_keeps_the_gate(self):
        self.by_number = {
            "1000": {"labels": [], "title": "Context", "body": "Notes for the reader.\n", "comments": []},
            "6936": {"labels": [], "title": "Catalog", "body": "There is a refund fee.\n", "comments": []},
        }
        self.assertDenied(self.two_issues("1000", "6936"), "#6936")

    def test_p0_on_the_context_issue_does_not_exempt_the_money_issue(self):
        self.by_number = {
            "1000": {"labels": [{"name": "P0"}], "title": "Context", "body": "", "comments": []},
            "6936": {"labels": [], "title": "Catalog", "body": "There is a refund fee.\n", "comments": []},
        }
        self.assertDenied(self.two_issues("1000", "6936"), "#6936")

    def test_two_ordinary_issues_need_no_grill_record(self):
        self.by_number = {
            "1000": {"labels": [], "title": "Context", "body": "Notes for the reader.\n", "comments": []},
            "6936": {"labels": [], "title": "Catalog", "body": "A new page.\n", "comments": []},
        }
        self.assertAllowed(self.two_issues("1000", "6936"))

    def test_a_negation_is_not_a_grill_record(self):
        self.reserve()
        for body in (
            "The owner has not approved the grill results",
            "grill awaiting owner approval",
            "not Grill approved: coordinator 2026-11-14",
            "Grill approved: coordinator 2026-11-14 extra",
            "Grill approved: coordinator",
        ):
            with self.subTest(body=body):
                self.grill_comment(body=body)
                self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_a_builder_cannot_record_the_grill(self):
        self.reserve()
        self.grill_comment(login="builder-bot", association="CONTRIBUTOR")
        self.assertDenied(self.BUILD, "coordinator's approval of the grill results")
        self.issue["comments"] = [{"body": "Grill approved: coordinator 2026-11-14"}]
        self.assertDenied(self.BUILD, "coordinator's approval of the grill results")

    def test_owner_fixed_form_allows_the_build(self):
        self.reserve()
        self.grill_comment(who="owner", date="2026-11-04")
        self.assertAllowed(self.BUILD)

    def test_configured_approver_login_allows_the_build(self):
        folder = os.path.join(self.home, ".claude", "hooks")
        os.makedirs(folder)
        with open(os.path.join(folder, "guard-config.json"), "w") as f:
            json.dump({"grill_approvers": ["coordinator-bot"]}, f)
        self.reserve()
        self.grill_comment(login="coordinator-bot", association="CONTRIBUTOR")
        self.assertAllowed(self.BUILD)


class GrillRecordDoc(unittest.TestCase):
    def test_team_md_states_the_record_and_the_production_waiver(self):
        path = os.path.normpath(os.path.join(
            os.path.dirname(HOOK), "..", "..", "docs", "agents", "team.md"))
        with open(path) as f:
            text = f.read()
        for needle in (
            "Grill approved: coordinator YYYY-MM-DD",
            "Grill approved: owner YYYY-MM-DD",
            "Grill approved: elon YYYY-MM-DD",
            "grill_approvers",
            "speed bump",
            "not proof of who wrote it",
            "reminder against mistakes, not a security boundary",
            "git fetch origin main",
            "refs/remotes/origin/main:docs/agents/deploy-facts.md",
            "* Production data: production holds only test data",
            "退費",
            "收費",
            "定價",
            "付費",
            "費用",
            "收款",
            "金額",
            "價目",
            "tuition",
            "paid",
            "charge",
        ):
            self.assertIn(needle, text)


class ReleaseManagerModes(unittest.TestCase):
    """release-manager.md keeps the deploy run restriction and the role:ops PR authority (#2815)."""
    ROLE = os.path.normpath(os.path.join(
        os.path.dirname(HOOK), "..", "agents", "release-manager.md"))
    DEPLOY = ("**Deploy run**", "read only for application code", "Never edit app code",
              "never commit ad hoc app fixes", "never merge PRs", "In a deploy run, never:")
    OPS = ("**`role:ops` engineering ticket**", "`mingster/issue-<N>`", "`Allowed files`",
           "commit on that task branch", "open a PR with `Closes #N`", "Never run `ship.sh`")

    @classmethod
    def missing(cls, text):
        return [n for n in cls.DEPLOY + cls.OPS if n not in text]

    def test_role_file_states_both_modes(self):
        with open(self.ROLE) as f:
            self.assertEqual(self.missing(f.read()), [])

    def test_removing_the_deploy_restriction_fails(self):
        with open(self.ROLE) as f:
            lines = f.read().splitlines()
        stripped = "\n".join(l for l in lines if not l.startswith("- **Deploy run**"))
        self.assertIn("read only for application code", self.missing(stripped))


class GrillGateRepo(Gate):
    """A spec naming dotfiles#<n> reads that issue in the dotfiles repo, not the project's own."""
    def setUp(self):
        super().setUp()
        self.reserve()
        previous = os.environ.get("DOTFILES_REPO")
        os.environ["DOTFILES_REPO"] = "acme/dotfiles"
        self.addCleanup(lambda: os.environ.pop("DOTFILES_REPO", None) if previous is None
                        else os.environ.__setitem__("DOTFILES_REPO", previous))

    def spec(self, ref):
        return (
            "~/dotfiles/script/worker-startup.sh --run r1 --from term_abc --spec - <<'EOF'\n"
            f"Refs {ref}. You are fullstack-dev.{BRIEF_SECTIONS}EOF"
        )

    def reset_log(self):
        if os.path.exists(self.gh_log):
            os.remove(self.gh_log)

    def test_dotfiles_issue_is_read_in_the_dotfiles_repo(self):
        for ref in ("dotfiles#522", "acme/dotfiles#522"):
            self.reset_log()
            self.grill_comment(who="owner")
            self.assertAllowed(self.spec(ref))
            calls = self.gh_calls()
            self.assertEqual(len(calls), 1, calls)
            self.assertIn("issue view 522", calls[0])
            self.assertIn("-R acme/dotfiles", calls[0])

    def test_dotfiles_issue_without_approval_denied_naming_the_repo(self):
        self.assertDenied(self.spec("dotfiles#522"), "acme/dotfiles#522")

    def test_bare_issue_number_has_no_repo_flag(self):
        for ref in ("#7114", "project#7114", "acme/project#7114"):
            self.reset_log()
            self.assertDenied(self.spec(ref), "#7114")
            calls = self.gh_calls()
            self.assertEqual(len(calls), 1, calls)
            self.assertIn("issue view 7114", calls[0])
            self.assertNotIn("-R", calls[0])

    def test_worktree_selector_stays_on_this_repo(self):
        cmd = (
            "~/dotfiles/script/worker-startup.sh --run r1 --worktree issue:4242 --from term_abc --spec - <<'EOF'\n"
            "You are fullstack-dev. See dotfiles#522\nEOF"
        )
        self.assertDenied(cmd, "#4242")
        self.assertNotIn("-R", self.gh_calls()[0])


class GrillGateCrossRepoBrief(Gate):
    """A bare #N in a brief whose first Refs line names the dotfiles repo is that repo's issue."""
    def setUp(self):
        super().setUp()
        self.reserve()
        previous = os.environ.pop("DOTFILES_REPO", None)
        if previous is not None:
            self.addCleanup(os.environ.__setitem__, "DOTFILES_REPO", previous)

    def spec(self, text):
        return (
            "~/dotfiles/script/worker-startup.sh --run r1 --from term_abc --spec - <<'EOF'\n"
            f"{text} You are fullstack-dev.{BRIEF_SECTIONS}EOF"
        )

    def test_bare_number_follows_the_refs_repo(self):
        self.grill_comment(who="owner")
        self.assertAllowed(self.spec("Refs acme/dotfiles#1107. Also see #1093."))
        calls = self.gh_calls()
        self.assertEqual(len(calls), 2, calls)
        self.assertTrue(all("-R acme/dotfiles" in c for c in calls), calls)

    def test_first_bare_refs_line_keeps_the_current_repo(self):
        self.grill_comment(who="owner")
        self.assertAllowed(self.spec("Refs #7114.\nQuoted: Refs acme/dotfiles#1107.\nAlso see #7115."))
        calls = self.gh_calls()
        self.assertTrue(any("7114" in c and "-R" not in c for c in calls), calls)
        self.assertTrue(any("7115" in c and "-R" not in c for c in calls), calls)

    def test_missing_env_reads_repo_from_refs_line(self):
        self.assertDenied(self.spec("Refs acme/dotfiles#1107."), "acme/dotfiles#1107")
        self.assertIn("-R acme/dotfiles", self.gh_calls()[0])

    def test_missing_env_reads_repo_from_dotfiles_checkout(self):
        checkout = os.path.join(self.home, "dotfiles")
        sh(self.home, "git", "init", "-q", checkout)
        sh(checkout, "git", "remote", "add", "origin", "https://github.com/acme/dotfiles.git")
        self.assertDenied(self.spec("Refs dotfiles#1107."), "acme/dotfiles#1107")
        self.assertIn("-R acme/dotfiles", self.gh_calls()[0])
        self.assertNotIn("OWNER/dotfiles", self.gh_calls()[0])


class CursorWorkerScript(Gate):
    """start-cursor-worker.sh takes the same grill check; its --spec is a brief file."""
    SCRIPT = "~/dotfiles/script/start-cursor-worker.sh --run r1 --title t --model composer-2.5 --from term_abc --name n --repo id:x"

    def write_brief(self, text):
        with open(os.path.join(self.home, "brief.md"), "w") as f:
            f.write(text)

    def test_build_brief_without_approval_denied(self):
        self.reserve()
        self.write_brief("Refs #7114. You are fullstack-dev." + BRIEF_SECTIONS)
        self.assertDenied(f"{self.SCRIPT} --spec brief.md", "#7114")

    def test_build_brief_with_approval_allowed(self):
        self.reserve()
        self.write_brief("Refs #7114. You are fullstack-dev." + BRIEF_SECTIONS)
        self.grill_comment()
        self.assertAllowed(f"{self.SCRIPT} --spec brief.md")

    def test_ordinary_brief_needs_no_grill_record(self):
        self.write_brief("Refs #7114. You are fullstack-dev." + BRIEF_SECTIONS)
        self.assertAllowed(f"{self.SCRIPT} --spec brief.md")

    def test_unreadable_brief_is_denied(self):
        self.assertDenied(f"{self.SCRIPT} --spec missing.md", "could not be read")

    def test_brief_without_a_build_role_passes(self):
        self.write_brief("Refs #7114. You are qa-sdet." + BRIEF_SECTIONS)
        self.assertAllowed(f"{self.SCRIPT} --spec brief.md")

    def test_remote_run_is_not_denied_for_a_missing_lead(self):
        # The script reads the lead from ORCA_TERMINAL_HANDLE when --from is absent.
        self.write_brief("Refs #7114. You are qa-sdet." + BRIEF_SECTIONS)
        self.assertAllowed(f"{self.SCRIPT.replace('--from term_abc', '')} --spec brief.md --on remote-host")


class WorkerBrief(Gate):
    """The grill gate reads the brief the worker really gets, not the whole Bash string."""

    def setUp(self):
        super().setUp()
        self.reserve()
    START = "~/dotfiles/script/worker-startup.sh --run r1 --from term_abc"
    NOTES = "cat > notes.md <<'EOF'\nfullstack-dev finished #1111\nEOF\n"
    BRIEF = "Refs acme/project-a#6936. You are fullstack-dev." + BRIEF_SECTIONS
    REVIEW = "Refs #6936. You are qa-sdet." + BRIEF_SECTIONS

    def write_brief(self, text=BRIEF):
        with open(os.path.join(self.home, "brief.md"), "w") as f:
            f.write(text)

    def test_earlier_heredoc_does_not_make_a_reviewer_a_build_worker(self):
        self.write_brief(self.REVIEW)
        self.assertAllowed(f"{self.NOTES}{self.START} --spec brief.md")

    def test_earlier_heredoc_does_not_decide_the_issue(self):
        self.write_brief("Refs #6936. You are fullstack-dev." + BRIEF_SECTIONS)
        self.assertDenied(f"{self.NOTES}{self.START} --spec brief.md", "#6936")

    def test_spec_file_in_this_commands_heredoc_is_checked(self):
        self.assertDenied(f"cat > new.md <<'EOF'\n{self.BRIEF}EOF\n{self.START} --spec-file new.md", "#6936")

    def test_spec_file_from_stdin_heredoc_is_checked(self):
        self.assertDenied(f"{self.NOTES}{self.START} --spec-file - <<'EOF'\n{self.BRIEF}EOF", "#6936")

    def test_cat_substitution_is_read(self):
        self.write_brief()
        self.assertDenied(f"{self.START} --spec brief.md", "#6936")

    def test_cat_substitution_of_a_review_brief_not_gated(self):
        self.write_brief(self.REVIEW)
        self.assertAllowed(f"{self.NOTES}{self.START} --spec brief.md")

    def test_cat_substitution_with_home_path_is_read(self):
        self.write_brief()
        self.assertDenied(f"{self.START} --spec ~/brief.md", "#6936")
        self.assertDenied(f'{self.START} --spec "$HOME/brief.md"', "#6936")

    def test_redirect_substitution_is_read(self):
        self.write_brief()
        self.assertDenied(f"{self.START} --spec-file brief.md", "#6936")

    def test_heredoc_inside_the_substitution_is_read(self):
        self.assertDenied(f"{self.NOTES}{self.START} --spec - <<'EOF'\n{self.BRIEF}EOF", "#6936")
        self.assertAllowed(f"{self.NOTES}{self.START} --spec - <<'EOF'\n{self.REVIEW}EOF")

    def test_unreadable_brief_falls_back_to_the_whole_command(self):
        self.assertDenied(f"echo fullstack-dev '#6936'; {self.START} --spec missing.md", "could not be read")


class OwningLead(Gate):
    DIRECT = 'orca orchestration worker-start --agent claude --spec "Refs #6936. You are qa-sdet.' + BRIEF_SECTIONS + '"'
    WRAPPER = "~/dotfiles/script/worker-startup.sh --run r1 --spec - <<'EOF'\nRefs #6936. You are qa-sdet." + BRIEF_SECTIONS + "EOF"

    def test_remote_worker_without_lead_denied(self):
        for flag in ("--environment bluedevil", "--on bluedevil", "--pairing-code orca://pair?x=1"):
            self.assertDenied(f"{self.DIRECT} {flag}", "worker-startup.sh")

    def test_remote_worker_with_lead_allowed(self):
        cmd = "~/dotfiles/script/worker-startup.sh --run r1 --on bluedevil --from term_abc --spec - <<'EOF'\nRefs #6936. You are qa-sdet." + BRIEF_SECTIONS + "EOF"
        self.assertAllowed(cmd)

    def test_remote_worker_with_lead_equals_form_allowed(self):
        cmd = "~/dotfiles/script/worker-startup.sh --run r1 --on bluedevil --from=term_abc --spec - <<'EOF'\nRefs #6936. You are qa-sdet." + BRIEF_SECTIONS + "EOF"
        self.assertAllowed(cmd)

    def test_local_worker_without_lead_allowed(self):
        self.assertDenied(self.DIRECT, "worker-startup.sh")
        self.assertAllowed(self.WRAPPER)


class BriefLintGate(Gate):
    SCRIPT = "~/dotfiles/script/start-cursor-worker.sh --run r1 --title t --model composer-2.5 --from term_abc --name n --repo id:x"
    WRAPPER = "~/dotfiles/script/worker-startup.sh --run r1 --from term_abc"
    FULL_BRIEF = "Refs dotfiles#717" + BRIEF_SECTIONS

    def write_brief(self, text, name="brief.md"):
        with open(os.path.join(self.home, name), "w") as f:
            f.write(text)

    def test_inline_spec_missing_parts_denied_and_points_to_agent_brief(self):
        cmd = f"{self.WRAPPER} --spec - <<'EOF'\nRefs dotfiles#717\n## Acceptance\n- [ ] ok\nEOF"
        reason = self.bash(cmd)
        self.assertIsNotNone(reason)
        for missing in ("Out of scope", "Verify", "~/.agents/skills/triage/AGENT-BRIEF.md"):
            self.assertIn(missing, reason)

    def test_inline_spec_complete_allowed(self):
        cmd = f"{self.WRAPPER} --spec - <<'EOF'\n{self.FULL_BRIEF}EOF"
        self.assertAllowed(cmd)

    def test_spec_file_incomplete_denied_and_complete_allowed(self):
        self.write_brief("Refs #1\n## Acceptance\n- [ ] x\n")
        reason = self.bash(f"{self.WRAPPER} --spec-file brief.md")
        self.assertIsNotNone(reason)
        self.assertIn("Out of scope", reason)
        self.assertIn("~/.agents/skills/triage/AGENT-BRIEF.md", reason)
        self.write_brief(self.FULL_BRIEF)
        self.assertAllowed(f"{self.WRAPPER} --spec-file brief.md")

    def test_cursor_worker_script_incomplete_denied_and_complete_allowed(self):
        self.write_brief("Refs #1\n## Verify\nrun tests\n")
        reason = self.bash(f"{self.SCRIPT} --spec brief.md")
        self.assertIsNotNone(reason)
        self.assertIn("Acceptance", reason)
        self.assertIn("~/.agents/skills/triage/AGENT-BRIEF.md", reason)
        self.write_brief(self.FULL_BRIEF)
        self.assertAllowed(f"{self.SCRIPT} --spec brief.md")

    def test_missing_brief_lint_script_fails_closed(self):
        prev = os.environ.get("BRIEF_LINT")
        os.environ["BRIEF_LINT"] = os.path.join(self.home, "no-such-brief-lint.sh")
        self.addCleanup(lambda: os.environ.pop("BRIEF_LINT", None) if prev is None
                        else os.environ.__setitem__("BRIEF_LINT", prev))
        cmd = f"{self.WRAPPER} --spec - <<'EOF'\n{self.FULL_BRIEF}EOF"
        self.assertDenied(cmd, "AGENT-BRIEF.md")


class CompactReminder(unittest.TestCase):
    def command(self):
        with open(SETTINGS) as f:
            groups = json.load(f)["hooks"]["SessionStart"]
        return next(h["command"] for g in groups if g["matcher"] == "compact" for h in g["hooks"])

    def test_checklist_replaces_the_rescan_advice(self):
        text = self.command()
        self.assertNotIn("Do not re-scan", text)
        for needle in (".claude/agents/<role>.md", ".agents/skills/orca-adapter/ORCA-ADAPTER.md",
                       "Pre-build grill gate", "docs/agents/team.md",
                       "do not raise host or provider caps",
                       "do not commit or open a PR while the owner is discussing"):
            self.assertIn(needle, text)

    def test_command_runs_and_prints_the_checklist(self):
        out = subprocess.run(["sh", "-c", self.command()], capture_output=True, text=True)
        self.assertEqual(out.returncode, 0)
        self.assertIn("ORCA-ADAPTER.md", out.stdout)


if __name__ == "__main__":
    unittest.main()
