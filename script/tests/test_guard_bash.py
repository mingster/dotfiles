"""#3347: architect-pm may write Status: Accepted in docs/intent/<folder>/spec.md only when
the sibling docs/intent/<folder>/intent.md is already Accepted with an owner approval reference.

Run: python3 -m unittest script/tests/test_guard_bash.py
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
HOOK = os.path.join(ROOT, "templates", "agent-team", ".claude", "hooks", "guard-bash.py")


class ArchitectPmSpecInheritsAcceptedTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        base = os.path.realpath(self._tmp.name)
        self.home = os.path.join(base, "home")
        self.repo = os.path.join(base, "repo")
        os.makedirs(self.home, exist_ok=True)
        os.makedirs(os.path.join(self.repo, "docs", "intent"), exist_ok=True)
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        subprocess.run(["git", "-C", self.repo, "config", "user.email", "test@example.com"], check=True)
        subprocess.run(["git", "-C", self.repo, "config", "user.name", "Test"], check=True)
        self.transcript = os.path.join(base, "pm.jsonl")
        body = (
            "You are working inside Orca, a multi-agent IDE. You are a dispatched worker.\n"
            "=== TASK ===\n"
            "Worker role: architect-pm\n"
        )
        with open(self.transcript, "w", encoding="utf-8") as fh:
            fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": body}}) + "\n")

    def _run_guard(self, tool_name: str, tool_input: dict) -> tuple[str, str]:
        payload = {
            "tool_name": tool_name,
            "cwd": self.repo,
            "transcript_path": self.transcript,
            "tool_input": tool_input,
        }
        env = {**os.environ, "HOME": self.home}
        env.pop("WORKER_ROLE", None)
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

    def assertAllowed(self, tool_name: str, tool_input: dict, msg: str = ""):
        decision, reason = self._run_guard(tool_name, tool_input)
        self.assertEqual(decision, "allow", f"expected allow ({msg}), got {decision}: {reason}")

    def assertDenied(self, tool_name: str, tool_input: dict, needle: str = "", msg: str = ""):
        decision, reason = self._run_guard(tool_name, tool_input)
        self.assertEqual(decision, "deny", f"expected deny ({msg}), got {decision}: {reason}")
        if needle:
            self.assertIn(needle, reason, f"expected {needle!r} in deny reason: {reason}")

    def test_spec_allowed_when_sibling_intent_accepted_with_owner_ref(self):
        cases = (
            (
                "owner-approved-header",
                "# Demo\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\n"
                "Owner-approved: alice 2026-12-31 (#42)\n",
            ),
            (
                "inline-status-pr-ref",
                "# Demo\n\nStatus: Accepted 2026-12-31 (owner, PR #1234)\n",
            ),
            (
                "approved-by-header",
                "# Demo\n\n**Status:** Accepted 2026-12-31\n**Approved by:** owner (2026-12-31)\n",
            ),
            (
                "grill-approved-owner",
                "# Demo\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\n"
                "Grill approved: owner 2026-12-31 (1:A 2:A)\n",
            ),
            (
                "header-owner-accepted-prose",
                "# Demo\n\nStatus: Accepted 2026-12-31\nThe owner accepted this intent on 2026-12-31.\n\n## Problem\nDetails.\n",
            ),
        )
        for idx, (label, intent_body) in enumerate(cases):
            folder = f"docs/intent/2026-12-31-ok-{idx}"
            self._write_file(f"{folder}/intent.md", intent_body)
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

    def test_spec_edit_and_multiedit_allowed_under_accepted_sibling_intent(self):
        folder = "docs/intent/2026-12-31-edit-ok"
        self._write_file(
            f"{folder}/intent.md",
            "# Demo\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\nOwner-approved: owner 2026-12-31 (#99)\n",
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

    def test_intent_md_itself_still_refused_even_with_owner_ref(self):
        intent = self._write_file(
            "docs/intent/2026-12-31-self/intent.md",
            "# Demo\n\nStatus: Proposed 2026-12-31\nOwner-approved: owner 2026-12-31 (#10)\n",
        )
        self.assertDenied(
            "Write",
            {
                "file_path": intent,
                "content": "# Demo\n\nStatus: Accepted 2026-12-31\nOwner-approved: owner 2026-12-31 (#10)\n",
            },
            needle="Proposed",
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

    def test_spec_refused_when_sibling_intent_missing_or_unaccepted(self):
        missing_spec = os.path.join(self.repo, "docs/intent/2026-12-31-missing/spec.md")
        self.assertDenied(
            "Write",
            {"file_path": missing_spec, "content": "# Spec\n\nStatus: Accepted 2026-12-31\n"},
            needle="Proposed",
            msg="missing sibling intent.md",
        )

        refused_intents = (
            (
                "proposed-only",
                "# Demo\n\nStatus: Proposed 2026-12-31\nOwner-approved: owner 2026-12-31 (#1)\n",
            ),
            (
                "negated-not-accepted",
                "# Demo\n\nStatus: Proposed 2026-12-31 (not owner accepted)\nOwner-approved: owner 2026-12-31 (#1)\n",
            ),
            (
                "rejected-status",
                "# Demo\n\nStatus: Accepted 2026-12-30 · Rejected 2026-12-31\nOwner-approved: owner 2026-12-31 (#1)\n",
            ),
            (
                "accepted-without-owner-ref",
                "# Demo\n\nStatus: Accepted 2026-12-31\n\n## Problem\nA shop owner approved a booking.\n",
            ),
            (
                "accepted-with-pending-owner-ref",
                "# Demo\n\nStatus: Accepted 2026-12-31\nOwner-approved: pending\n",
            ),
            (
                "accepted-with-coordinator-only-grill",
                "# Demo\n\nStatus: Accepted 2026-12-31\nGrill approved: coordinator 2026-12-31\n",
            ),
            (
                "accepted-inside-code-fence-only",
                "# Demo\n\nStatus: Proposed 2026-12-31\n\n```markdown\nStatus: Accepted 2026-12-31 (owner #1)\n```\n",
            ),
            (
                "second-status-line-rejected",
                "# Demo\n\nStatus: Accepted 2026-12-31 (owner #1)\nStatus: Rejected 2026-12-31\n",
            ),
        )
        for idx, (label, intent_body) in enumerate(refused_intents):
            folder = f"docs/intent/2026-12-31-bad-{idx}"
            self._write_file(f"{folder}/intent.md", intent_body)
            spec = self._write_file(f"{folder}/spec.md", "# Spec\n\nStatus: Proposed 2026-12-31\n")
            with self.subTest(case=label):
                self.assertDenied(
                    "Write",
                    {"file_path": spec, "content": "# Spec\n\nStatus: Accepted 2026-12-31\n"},
                    needle="Proposed",
                    msg=f"Write {label}",
                )
                self.assertDenied(
                    "Edit",
                    {"file_path": spec, "old_string": "Proposed 2026-12-31", "new_string": "Accepted 2026-12-31"},
                    needle="Proposed",
                    msg=f"Edit {label}",
                )

    def test_spec_rejected_status_non_spec_paths_bash_and_symlinks_refused(self):
        good_folder = "docs/intent/2026-12-31-good"
        good_intent = self._write_file(
            f"{good_folder}/intent.md",
            "# Demo\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\nOwner-approved: owner 2026-12-31 (#55)\n",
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
                    needle="Proposed",
                    msg=rel,
                )

        # Symlinked spec.md -> intent.md is refused.
        link_folder = os.path.join(self.repo, "docs/intent/2026-12-31-sym-spec")
        os.makedirs(link_folder, exist_ok=True)
        sym_intent = self._write_file(
            "docs/intent/2026-12-31-sym-spec/intent.md",
            "# Demo\n\nStatus: Accepted 2026-12-31 (owner #55)\n",
        )
        sym_spec = os.path.join(link_folder, "spec.md")
        os.symlink(sym_intent, sym_spec)
        self.assertDenied(
            "Write",
            {"file_path": sym_spec, "content": "# Spec\n\nStatus: Accepted 2026-12-31\n"},
            needle="Proposed",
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
            needle="Proposed",
            msg="symlinked sibling intent.md",
        )

        # Unreadable sibling intent.md fails closed.
        if os.geteuid() != 0:
            unreadable = self._write_file(
                "docs/intent/2026-12-31-unreadable/intent.md",
                "# Demo\n\nStatus: Accepted 2026-12-31 (owner #55)\n",
            )
            os.chmod(unreadable, 0)
            self.addCleanup(os.chmod, unreadable, 0o600)
            self.assertDenied(
                "Write",
                {
                    "file_path": os.path.join(self.repo, "docs/intent/2026-12-31-unreadable/spec.md"),
                    "content": "# Spec\n\nStatus: Accepted 2026-12-31\n",
                },
                needle="Proposed",
                msg="unreadable sibling intent.md",
            )


if __name__ == "__main__":
    unittest.main()
