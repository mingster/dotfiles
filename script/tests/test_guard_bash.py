"""#3347: architect-pm may write Status: Accepted in docs/intent/<folder>/spec.md only when
the regular UTF-8 sibling docs/intent/<folder>/intent.md has a top-level Status: line matching
script/check-intent-roots.sh containing Accepted and git commit history on that intent.md
carries a valid Owner-approved: commit trailer.

Run: python3 -m unittest script/tests/test_guard_bash.py
"""
from __future__ import annotations

import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
HOOK = os.path.join(ROOT, "templates", "agent-team", ".claude", "hooks", "guard-bash.py")
REFUSAL_EXAMPLE = 'Commit the accepted sibling intent.md with an "Owner-approved: <owner>" commit trailer first.'


class ArchitectPmSpecInheritsAcceptedTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        base = os.path.realpath(self._tmp.name)
        self.base = base
        self.home = os.path.join(base, "home")
        self.repo = os.path.join(base, "repo")
        os.makedirs(self.home, exist_ok=True)
        os.makedirs(os.path.join(self.repo, "docs", "intent"), exist_ok=True)
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        subprocess.run(["git", "-C", self.repo, "config", "user.email", "test@example.com"], check=True)
        subprocess.run(["git", "-C", self.repo, "config", "user.name", "Test"], check=True)
        self._write_file("README.md", "init\n")
        subprocess.run(["git", "-C", self.repo, "add", "README.md"], check=True)
        subprocess.run(["git", "-C", self.repo, "commit", "-qm", "init"], check=True)
        self.transcript = os.path.join(base, "pm.jsonl")
        body = (
            "You are working inside Orca, a multi-agent IDE. You are a dispatched worker.\n"
            "=== TASK ===\n"
            "Worker role: architect-pm\n"
        )
        with open(self.transcript, "w", encoding="utf-8") as fh:
            fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": body}}) + "\n")

    def _run_guard(self, tool_name: str, tool_input: dict, extra_env: dict | None = None, cwd: str | None = None) -> tuple[str, str]:
        payload = {
            "tool_name": tool_name,
            "cwd": cwd or self.repo,
            "transcript_path": self.transcript,
            "tool_input": tool_input,
        }
        env = {**os.environ, "HOME": self.home}
        env.pop("WORKER_ROLE", None)
        if extra_env:
            env.update(extra_env)
        proc = subprocess.run(
            [sys.executable, HOOK],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, f"hook failed: stderr={proc.stderr}")
        if not proc.stdout.strip():
            return "allow", ""
        out = json.loads(proc.stdout)["hookSpecificOutput"]
        return out["permissionDecision"], out.get("permissionDecisionReason", "")

    def _write_file(self, rel: str, content: str) -> str:
        full = os.path.join(self.repo, rel)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as fh:
            fh.write(content)
        return full

    def _commit_file(self, rel: str, content: str, message: str) -> str:
        full = self._write_file(rel, content)
        subprocess.run(["git", "-C", self.repo, "add", rel], check=True)
        subprocess.run(["git", "-C", self.repo, "commit", "-q", "-m", message, "--", rel], check=True)
        return full

    def assertAllowed(self, tool_name: str, tool_input: dict, msg: str = "", **kwargs):
        decision, reason = self._run_guard(tool_name, tool_input, **kwargs)
        self.assertEqual(decision, "allow", f"expected allow ({msg}), got {decision}: {reason}")

    def assertDenied(self, tool_name: str, tool_input: dict, needle: str = "", msg: str = "", **kwargs):
        decision, reason = self._run_guard(tool_name, tool_input, **kwargs)
        self.assertEqual(decision, "deny", f"expected deny ({msg}), got {decision}: {reason}")
        if needle:
            self.assertIn(needle, reason, f"expected {needle!r} in deny reason: {reason}")
        return reason

    def test_spec_allowed_with_capture_intent_and_git_owner_approved_trailer(self):
        cases = (
            (
                "standard-capture-intent",
                "# Demo intent\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\n"
                "Author: mingster\n\n## Problem\nDetails.\n",
                "docs(intent): accept demo intent\n\nOwner-approved: mingster 2026-12-31 (chat)\n",
            ),
            (
                "bold-status-colon-inside-squash-merge",
                "# Demo\n\n**Status:** Accepted 2026-12-31\nAuthor: mingster\n",
                "docs(intent): accept demo (#42)\n\n"
                "Owner-approved: Mingster 2026-12-31 (coordinator chat, mingster/dotfiles#42)\n\n"
                "Co-authored-by: Claude Opus <noreply@anthropic.com>\n",
            ),
            (
                "bold-status-colon-outside",
                "# Demo\n\n**Status**: Proposed 2026-12-30 · Accepted 2026-12-31\n",
                "docs(intent): accept demo\n\nRefs #42\nOwner-approved: alice 2026-12-31\n",
            ),
        )
        for idx, (label, intent_body, commit_msg) in enumerate(cases):
            folder = f"docs/intent/2026-12-31-ok-{idx}"
            self._commit_file(f"{folder}/intent.md", intent_body, commit_msg)
            spec = os.path.join(self.repo, f"{folder}/spec.md")
            with self.subTest(case=label):
                self.assertAllowed(
                    "Write",
                    {
                        "file_path": spec,
                        "content": "# Demo: spec\n\nStatus: Proposed 2026-12-31 · Accepted 2026-12-31 (inherits intent)\n",
                    },
                    msg=label,
                )

        # Follow-up typo edit commit on intent.md still inherits earlier Owner-approved trailer within last 20 commits.
        folder = "docs/intent/2026-12-31-ok-history"
        self._commit_file(
            f"{folder}/intent.md",
            "# Demo\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\nAuthor: mingster\n",
            "docs(intent): accept demo\n\nOwner-approved: mingster 2026-12-31\n",
        )
        self._commit_file(
            f"{folder}/intent.md",
            "# Demo\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\nAuthor: mingster\n\nTypo fix.\n",
            "docs(intent): fix typo in intent body\n",
        )
        self.assertAllowed(
            "Write",
            {
                "file_path": os.path.join(self.repo, f"{folder}/spec.md"),
                "content": "# Demo: spec\n\nStatus: Proposed 2026-12-31 · Accepted 2026-12-31 (inherits intent)\n",
            },
            msg="earlier Owner-approved commit in history",
        )

    def test_spec_edit_and_multiedit_allowed_under_accepted_sibling_intent(self):
        folder = "docs/intent/2026-12-31-edit-ok"
        self._commit_file(
            f"{folder}/intent.md",
            "# Demo\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\nAuthor: mingster\n",
            "docs(intent): accept demo\n\nOwner-approved: mingster 2026-12-31 (#99)\n",
        )
        spec = self._write_file(
            f"{folder}/spec.md",
            "# Demo: spec\n\nStatus: Proposed 2026-12-31\n\nBody.\n",
        )
        self.assertAllowed(
            "Edit",
            {
                "file_path": spec,
                "old_string": "Proposed 2026-12-31",
                "new_string": "Proposed 2026-12-31 · Accepted 2026-12-31 (inherits intent)",
            },
            msg="short Edit to Accepted",
        )
        self.assertAllowed(
            "MultiEdit",
            {
                "file_path": spec,
                "edits": [
                    {"old_string": "Body.", "new_string": "Updated body."},
                    {"old_string": "Status: Proposed 2026-12-31", "new_string": "Status: Accepted 2026-12-31"},
                ],
            },
            msg="MultiEdit to Accepted",
        )

    def test_intent_md_itself_still_refused_even_with_git_owner_trailer(self):
        intent = self._commit_file(
            "docs/intent/2026-12-31-self/intent.md",
            "# Demo\n\nStatus: Proposed 2026-12-31\nAuthor: mingster\n",
            "docs(intent): seed demo\n\nOwner-approved: mingster 2026-12-31 (#10)\n",
        )
        self.assertDenied(
            "Write",
            {
                "file_path": intent,
                "content": "# Demo\n\nStatus: Accepted 2026-12-31\nAuthor: mingster\n",
            },
            needle=REFUSAL_EXAMPLE,
            msg="Write Accepted to intent.md",
        )
        self.assertDenied(
            "Edit",
            {
                "file_path": intent,
                "old_string": "Proposed 2026-12-31",
                "new_string": "Proposed 2026-12-31 · Accepted 2026-12-31",
            },
            needle="Proposed",
            msg="Edit Accepted in intent.md",
        )

    def test_spec_refused_without_valid_git_owner_approved_trailer(self):
        no_trailer_cases = (
            (
                "coordinator-and-issue-number-only",
                "# Demo\n\nStatus: Accepted 2026-12-31 (coordinator, #3347)\n",
                "docs(intent): accept without owner trailer\n",
            ),
            (
                "shipped-pr-number-only",
                "# Demo\n\nStatus: Proposed 2026-10-01 · Accepted 2026-10-02 · Shipped 2026-10-12 (#1234)\n",
                "docs(intent): mark shipped\n",
            ),
            (
                "grill-approved-the-coordinator",
                "# Demo\n\nStatus: Accepted 2026-12-31\nGrill approved: the coordinator\n",
                "docs(intent): add coordinator grill line\n",
            ),
            (
                "owner-approval-required",
                "# Demo\n\nStatus: Accepted 2026-12-31\nOwner approval: required\n",
                "docs(intent): add owner approval required line\n",
            ),
            (
                "owner-approval-awaiting",
                "# Demo\n\nStatus: Accepted 2026-12-31\nOwner approval: awaiting\n",
                "docs(intent): add owner approval awaiting line\n",
            ),
            (
                "self-edited-file-prose-and-url-without-trailer",
                "# Demo\n\nStatus: Accepted 2026-12-31 (https://github.com/org/repo/pull/1)\n"
                "Owner-approved: mingster 2026-12-31 (#42)\n"
                "Approved by: owner\n"
                "The owner accepted this intent on 2026-12-31.\n",
                "docs(intent): self-edited prose only\n",
            ),
            (
                "git-trailer-empty",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): empty trailer\n\nOwner-approved:   \n",
            ),
            (
                "git-trailer-coordinator",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): coordinator trailer\n\nOwner-approved: coordinator 2026-12-31\n",
            ),
            (
                "git-trailer-the-coordinator",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): the coordinator trailer\n\nOwner-approved: the coordinator\n",
            ),
            (
                "git-trailer-required",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): required trailer\n\nOwner-approved: required\n",
            ),
            (
                "git-trailer-awaiting",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): awaiting trailer\n\nOwner-approved: awaiting owner\n",
            ),
            (
                "git-trailer-pending",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): pending trailer\n\nOwner-approved: pending\n",
            ),
            (
                "git-trailer-tbd",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): tbd trailer\n\nOwner-approved: TBD\n",
            ),
            (
                "git-trailer-intent-inheritance-ref",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): wrong trailer type\n\nOwner-approved: intent org/repo#42 accepted 2026-12-31\n",
            ),
            (
                "git-trailer-only-in-subject",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "Owner-approved: mingster 2026-12-31",
            ),
            (
                "git-trailer-indented-prose",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): indented prose\n\n  Owner-approved: mingster 2026-12-31\n",
            ),
        )
        for idx, (label, intent_body, commit_msg) in enumerate(no_trailer_cases):
            folder = f"docs/intent/2026-12-31-notrailer-{idx}"
            self._commit_file(f"{folder}/intent.md", intent_body, commit_msg)
            spec = self._write_file(f"{folder}/spec.md", "# Spec\n\nStatus: Proposed 2026-12-31\n")
            with self.subTest(case=label):
                self.assertDenied(
                    "Write",
                    {"file_path": spec, "content": "# Spec\n\nStatus: Accepted 2026-12-31\n"},
                    needle=REFUSAL_EXAMPLE,
                    msg=f"Write {label}",
                )
                self.assertDenied(
                    "Edit",
                    {"file_path": spec, "old_string": "Proposed 2026-12-31", "new_string": "Accepted 2026-12-31"},
                    needle=REFUSAL_EXAMPLE,
                    msg=f"Edit {label}",
                )

        # Untracked intent.md on disk (never committed) is refused even with prose claims.
        untracked_folder = "docs/intent/2026-12-31-untracked"
        self._write_file(
            f"{untracked_folder}/intent.md",
            "# Demo\n\nStatus: Accepted 2026-12-31\nOwner-approved: mingster 2026-12-31\n",
        )
        self.assertDenied(
            "Write",
            {
                "file_path": os.path.join(self.repo, f"{untracked_folder}/spec.md"),
                "content": "# Spec\n\nStatus: Accepted 2026-12-31\n",
            },
            needle=REFUSAL_EXAMPLE,
            msg="untracked sibling intent.md",
        )

    def test_spec_refused_on_missing_non_accepted_or_loose_status_intent(self):
        missing_spec = os.path.join(self.repo, "docs/intent/2026-12-31-missing/spec.md")
        self.assertDenied(
            "Write",
            {"file_path": missing_spec, "content": "# Spec\n\nStatus: Accepted 2026-12-31\n"},
            needle=REFUSAL_EXAMPLE,
            msg="missing sibling intent.md",
        )

        refused_intents = (
            ("proposed-only", "# Demo\n\nStatus: Proposed 2026-12-31\n"),
            ("negated-not-accepted", "# Demo\n\nStatus: Proposed 2026-12-31 (not Accepted)\n"),
            ("negated-not-owner-accepted", "# Demo\n\nStatus: Proposed 2026-12-31 (not owner Accepted)\n"),
            ("rejected-status", "# Demo\n\nStatus: Accepted 2026-12-30 · Rejected 2026-12-31\n"),
            ("second-status-line-rejected", "# Demo\n\nStatus: Accepted 2026-12-31\nStatus: Rejected 2026-12-31\n"),
            ("first-proposed-second-accepted", "# Demo\n\nStatus: Proposed 2026-12-30\nStatus: Accepted 2026-12-31\n"),
            ("bullet-status", "# Demo\n\n- Status: Accepted 2026-12-31\n"),
            ("blockquote-status", "# Demo\n\n> Status: Accepted 2026-12-31\n"),
            ("indented-status", "# Demo\n\n  Status: Accepted 2026-12-31\n"),
            ("lowercase-status-key", "# Demo\n\nstatus: Accepted 2026-12-31\n"),
            ("lowercase-accepted-word", "# Demo\n\nStatus: accepted 2026-12-31\n"),
            (
                "accepted-inside-code-fence-only",
                "# Demo\n\nStatus: Proposed 2026-12-31\n\n```markdown\nStatus: Accepted 2026-12-31\n```\n",
            ),
        )
        for idx, (label, intent_body) in enumerate(refused_intents):
            folder = f"docs/intent/2026-12-31-bad-{idx}"
            self._commit_file(
                f"{folder}/intent.md",
                intent_body,
                "docs(intent): commit fixture\n\nOwner-approved: mingster 2026-12-31\n",
            )
            spec = self._write_file(f"{folder}/spec.md", "# Spec\n\nStatus: Proposed 2026-12-31\n")
            with self.subTest(case=label):
                self.assertDenied(
                    "Write",
                    {"file_path": spec, "content": "# Spec\n\nStatus: Accepted 2026-12-31\n"},
                    needle=REFUSAL_EXAMPLE,
                    msg=f"Write {label}",
                )
                self.assertDenied(
                    "Edit",
                    {"file_path": spec, "old_string": "Proposed 2026-12-31", "new_string": "Accepted 2026-12-31"},
                    needle=REFUSAL_EXAMPLE,
                    msg=f"Edit {label}",
                )

    def test_spec_rejected_status_non_spec_paths_bash_symlinks_encoding_and_git_failure_refused(self):
        good_folder = "docs/intent/2026-12-31-good"
        good_intent = self._commit_file(
            f"{good_folder}/intent.md",
            "# Demo\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\nAuthor: mingster\n",
            "docs(intent): accept demo\n\nOwner-approved: mingster 2026-12-31 (#55)\n",
        )
        good_spec = self._write_file(f"{good_folder}/spec.md", "# Spec\n\nStatus: Proposed 2026-12-31\n")

        # Rejected stays refused on spec.md even with accepted sibling intent.
        self.assertDenied(
            "Write",
            {"file_path": good_spec, "content": "# Spec\n\nStatus: Rejected 2026-12-31\n"},
            needle="Rejected",
            msg="Write Rejected to spec.md",
        )
        self.assertDenied(
            "Edit",
            {"file_path": good_spec, "old_string": "Proposed 2026-12-31", "new_string": "Rejected 2026-12-31"},
            needle="Rejected",
            msg="Edit Rejected in spec.md",
        )

        # Bash content writes stay refused on spec.md.
        self.assertDenied(
            "Bash",
            {"command": f"printf 'Status: Accepted 2026-12-31\\n' > {good_spec}"},
            needle="Write or Edit",
            msg="Bash redirect to spec.md",
        )

        # Non-spec sibling, nested spec, and top-level docs/intent/spec.md stay refused.
        for rel in (
            f"{good_folder}/tickets.md",
            f"{good_folder}/nested/spec.md",
            "docs/intent/spec.md",
        ):
            target = os.path.join(self.repo, rel)
            with self.subTest(rel=rel):
                self.assertDenied(
                    "Write",
                    {"file_path": target, "content": "# Doc\n\nStatus: Accepted 2026-12-31\n"},
                    needle=REFUSAL_EXAMPLE,
                    msg=rel,
                )

        # Symlinked spec.md -> intent.md is refused.
        sym_intent = self._commit_file(
            "docs/intent/2026-12-31-sym-spec/intent.md",
            "# Demo\n\nStatus: Accepted 2026-12-31\n",
            "docs(intent): accept sym-spec\n\nOwner-approved: mingster 2026-12-31\n",
        )
        sym_spec = os.path.join(os.path.dirname(sym_intent), "spec.md")
        os.symlink(sym_intent, sym_spec)
        self.assertDenied(
            "Write",
            {"file_path": sym_spec, "content": "# Spec\n\nStatus: Accepted 2026-12-31\n"},
            needle=REFUSAL_EXAMPLE,
            msg="symlinked spec.md",
        )

        # Symlinked sibling intent.md -> another accepted intent is refused.
        sym_intent_dir = os.path.join(self.repo, "docs/intent/2026-12-31-sym-intent")
        os.makedirs(sym_intent_dir, exist_ok=True)
        os.symlink(good_intent, os.path.join(sym_intent_dir, "intent.md"))
        self.assertDenied(
            "Write",
            {
                "file_path": os.path.join(sym_intent_dir, "spec.md"),
                "content": "# Spec\n\nStatus: Accepted 2026-12-31\n",
            },
            needle=REFUSAL_EXAMPLE,
            msg="symlinked sibling intent.md",
        )

        # Non-UTF-8 sibling intent.md fails closed.
        bad_utf8_rel = "docs/intent/2026-12-31-bad-utf8/intent.md"
        bad_utf8_full = os.path.join(self.repo, bad_utf8_rel)
        os.makedirs(os.path.dirname(bad_utf8_full), exist_ok=True)
        with open(bad_utf8_full, "wb") as fh:
            fh.write(b"# Demo\n\nStatus: Accepted 2026-12-31\n\xff\xfe\n")
        subprocess.run(["git", "-C", self.repo, "add", bad_utf8_rel], check=True)
        subprocess.run(
            ["git", "-C", self.repo, "commit", "-q", "-m", "accept\n\nOwner-approved: mingster 2026-12-31", "--", bad_utf8_rel],
            check=True,
        )
        self.assertDenied(
            "Write",
            {
                "file_path": os.path.join(self.repo, "docs/intent/2026-12-31-bad-utf8/spec.md"),
                "content": "# Spec\n\nStatus: Accepted 2026-12-31\n",
            },
            needle=REFUSAL_EXAMPLE,
            msg="non-UTF-8 sibling intent.md",
        )

        # Unreadable sibling intent.md fails closed.
        if os.geteuid() != 0:
            unreadable = self._commit_file(
                "docs/intent/2026-12-31-unreadable/intent.md",
                "# Demo\n\nStatus: Accepted 2026-12-31\n",
                "docs(intent): accept unreadable\n\nOwner-approved: mingster 2026-12-31\n",
            )
            os.chmod(unreadable, 0)
            self.addCleanup(os.chmod, unreadable, 0o600)
            self.assertDenied(
                "Write",
                {
                    "file_path": os.path.join(self.repo, "docs/intent/2026-12-31-unreadable/spec.md"),
                    "content": "# Spec\n\nStatus: Accepted 2026-12-31\n",
                },
                needle=REFUSAL_EXAMPLE,
                msg="unreadable sibling intent.md",
            )

        # Git failure fails closed even on an otherwise valid accepted intent.
        bad_bin = os.path.join(self.base, "bad-bin")
        os.makedirs(bad_bin, exist_ok=True)
        fake_git = os.path.join(bad_bin, "git")
        with open(fake_git, "w", encoding="utf-8") as fh:
            fh.write("#!/usr/bin/env sh\nexit 128\n")
        os.chmod(fake_git, os.stat(fake_git).st_mode | stat.S_IXUSR)
        self.assertDenied(
            "Write",
            {"file_path": good_spec, "content": "# Spec\n\nStatus: Accepted 2026-12-31\n"},
            needle=REFUSAL_EXAMPLE,
            msg="git log failure fails closed",
            extra_env={"PATH": bad_bin + os.pathsep + os.environ.get("PATH", "")},
        )

        # Non-git directory fails closed.
        non_git = os.path.join(self.base, "non-git")
        non_git_intent = os.path.join(non_git, "docs/intent/2026-12-31-nogit/intent.md")
        os.makedirs(os.path.dirname(non_git_intent), exist_ok=True)
        with open(non_git_intent, "w", encoding="utf-8") as fh:
            fh.write("# Demo\n\nStatus: Accepted 2026-12-31\nOwner-approved: mingster 2026-12-31\n")
        self.assertDenied(
            "Write",
            {
                "file_path": os.path.join(non_git, "docs/intent/2026-12-31-nogit/spec.md"),
                "content": "# Spec\n\nStatus: Accepted 2026-12-31\n",
            },
            needle=REFUSAL_EXAMPLE,
            msg="non-git directory fails closed",
            cwd=non_git,
        )


if __name__ == "__main__":
    unittest.main()
