"""Tests for .claude/hooks/rule-checks.py, the mechanical CLAUDE.md and AGENTS.md rules.

Run from the repo root: python3 -m unittest discover -s templates/agent-team/.claude/hooks/tests
The hook runs as Claude Code does (JSON on stdin).
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HOOKS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK = os.path.join(HOOKS, "rule-checks.py")
SETTINGS = os.path.join(os.path.dirname(HOOKS), "settings.json")
GATE = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(HOOKS)))), "script", "pr-body-gate.py")
NAME = "Claude " + "Code"
# A body both pr-body-gate.py and a repo's bin/check-pr-body.sh accept.
VALID = ("Closes #1\n\n## Readers\n- none because no existing function changed\n\nPerf: n/a\n"
         "Mobile parity: ops-only\n\n## Self-check\nCommand: python3 -m unittest\nOK\n\n"
         "Builder: agent=claude model=opus\n")
FAKE_REPO_CHECK = """#!/usr/bin/env bash
[ -f "$1" ] || { echo "no such file: $1"; exit 2; }
body=$(cat "$1")
grep -q '^## Readers' <<<"$body" || { echo 'PROBLEM: missing ## Readers section'; exit 1; }
echo 'PR body OK'
"""


class RuleChecksTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="rule-checks-")
        self.addCleanup(shutil.rmtree, self.dir, ignore_errors=True)
        self.env = dict(os.environ, PR_BODY_GATE=GATE)

    def run_hook(self, event, tool, tool_input, process_cwd=None):
        payload = {"hook_event_name": event, "tool_name": tool, "tool_input": tool_input, "cwd": self.dir}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True,
                             capture_output=True, timeout=20, cwd=process_cwd, env=self.env)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)["hookSpecificOutput"] if out.stdout.strip() else None

    def bash(self, command):
        return self.run_hook("PreToolUse", "Bash", {"command": command})

    def assert_denied(self, result, needle=""):
        self.assertIsNotNone(result)
        self.assertEqual(result["permissionDecision"], "deny")
        self.assertIn(needle, result["permissionDecisionReason"])

    # Row 1: assistant product name in PR or issue text
    def test_product_name_in_pr_body_is_denied(self):
        self.assert_denied(self.bash(f'gh pr create --title "x" --body "Built with {NAME}"'), "product name")

    def test_product_name_in_issue_comment_heredoc_is_denied(self):
        self.assert_denied(self.bash(f"gh issue comment 5 --body \"$(cat <<'EOF'\nmade by {NAME}\nEOF\n)\""))

    def test_product_name_in_title_is_denied(self):
        self.assert_denied(self.bash(f'gh pr edit 3 --title "{NAME} fix"'))

    def test_product_name_in_body_file_is_denied(self):
        path = os.path.join(self.dir, "body.md")
        with open(path, "w") as f:
            f.write(f"Generated with {NAME}\n")
        self.assert_denied(self.bash(f"gh pr create --title x --body-file {path}"))

    def test_clean_pr_body_is_allowed(self):
        self.assertIsNone(self.bash(f'gh pr create --title "x" --body "Fixes the hook\n{VALID}"'))

    def test_clean_body_file_is_allowed(self):
        path = os.path.join(self.dir, "body.md")
        with open(path, "w") as f:
            f.write("Plain text\n" + VALID)
        self.assertIsNone(self.bash(f"gh pr create --title x --body-file {path}"))

    def test_product_name_outside_gh_text_commands_is_allowed(self):
        self.assertIsNone(self.bash(f'echo "{NAME}"'))
        self.assertIsNone(self.bash(f'gh pr view 3 --json title # {NAME}'))

    # Row 2: Test plan heading
    def test_test_plan_heading_is_denied(self):
        self.assert_denied(self.bash('gh pr create --title x --body "## Why\nx\n\n## Test plan\n- run"'), "Test plan")

    def test_test_plan_heading_in_body_file_is_denied(self):
        path = os.path.join(self.dir, "body.md")
        with open(path, "w") as f:
            f.write("## Why\nx\n### Test Plan\n- run\n")
        self.assert_denied(self.bash(f"gh pr edit 2 --body-file {path}"), "Test plan")

    def test_test_plan_in_prose_is_allowed(self):
        self.assertIsNone(self.bash(f'gh pr create --title x --body "The test plan section is gone\n{VALID}"'))

    # Row 6: PR body gate (pr-body-gate.py, then the repo's bin/check-pr-body.sh) before the PR is sent
    def with_repo_check(self, script=FAKE_REPO_CHECK):
        os.mkdir(os.path.join(self.dir, ".git"))
        os.mkdir(os.path.join(self.dir, "bin"))
        with open(os.path.join(self.dir, "bin", "check-pr-body.sh"), "w") as f:
            f.write(script)

    def test_anthropic_builder_is_denied_naming_the_providers(self):
        body = VALID.replace("agent=claude", "agent=anthropic")
        result = self.bash(f'gh pr create --title x --body "{body}"')
        self.assert_denied(result, "Builder: agent=<provider> model=<model>")
        for provider in ("claude", "antigravity", "grok", "cursor"):
            self.assertIn(provider, result["permissionDecisionReason"])
        self.assertIn("Builder: agent=claude model=opus", result["permissionDecisionReason"])

    def test_missing_self_check_is_denied(self):
        body = VALID.split("## Self-check")[0] + "Builder: agent=claude model=opus\n"
        self.assert_denied(self.bash(f'gh pr create --title x --body "{body}"'), "## Self-check")

    def test_draft_pr_is_gated_too(self):
        self.assert_denied(self.bash('gh pr create --draft --title x --body "short"'), "Self-check")

    def test_missing_readers_is_denied_by_repo_check(self):
        self.with_repo_check()
        body = VALID.replace("## Readers\n- none because no existing function changed\n", "")
        self.assert_denied(self.bash(f'gh pr create --title x --body "{body}"'), "missing ## Readers section")

    def test_valid_body_passes_gate_and_repo_check(self):
        self.with_repo_check()
        self.assertIsNone(self.bash(f'gh pr create --title x --body "{VALID}"'))

    def test_body_file_path_is_checked(self):
        path = os.path.join(self.dir, "body.md")
        with open(path, "w") as f:
            f.write(VALID.replace("agent=claude", "agent=anthropic"))
        self.assert_denied(self.bash("gh pr create --title x --body-file body.md"), "Builder:")
        self.assert_denied(self.bash(f"gh pr create --title x -F {path}"), "Builder:")
        with open(path, "w") as f:
            f.write(VALID)
        self.assertIsNone(self.bash(f"gh pr create --title x --body-file={path}"))

    def test_body_file_stdin_heredoc_is_checked(self):
        bad = VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f"gh pr create --title x --body-file - <<'EOF'\n{bad}EOF"), "Builder:")
        self.assertIsNone(self.bash(f"gh pr create --title x --body-file - <<'EOF'\n{VALID}EOF"))

    def test_body_command_substitution_heredoc_is_checked(self):
        bad = VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f"gh pr create --title x --body \"$(cat <<'EOF'\n{bad}EOF\n)\""), "Builder:")
        self.assertIsNone(self.bash(f"gh pr create --title x --body \"$(cat <<'EOF'\n{VALID}EOF\n)\""))

    def test_pr_edit_with_body_is_checked(self):
        self.assert_denied(self.bash('gh pr edit 12 --body "short"'), "Self-check")
        self.assert_denied(self.bash('gh pr edit 12 -b "short"'), "Self-check")

    def test_flags_of_other_commands_in_the_line_are_ignored(self):
        path = os.path.join(self.dir, "body.md")
        with open(path, "w") as f:
            f.write(VALID)
        self.assertIsNone(self.bash(f'git commit -F /nonexistent && gh pr create --title x --body-file {path}'))

    def test_reads_and_title_edits_are_allowed(self):
        self.with_repo_check()
        for command in ('gh pr edit 123 --title "new"', "gh pr view 3", "gh pr list", "gh pr checks 3",
                        'gh pr comment 3 --body "looks good"', "gh pr edit 3 --add-label bug"):
            self.assertIsNone(self.bash(command), command)

    def test_fill_without_body_is_allowed(self):
        self.assertIsNone(self.bash("gh pr create --fill"))
        self.assertIsNone(self.bash("gh pr create --fill-first --draft"))

    def test_body_the_hook_cannot_read_is_allowed(self):
        self.assertIsNone(self.bash('gh pr create --title x --body "$BODY"'))
        self.assertIsNone(self.bash("cat b.md | gh pr create --title x --body-file -"))

    def test_missing_gate_and_repo_check_allow(self):
        self.env = dict(os.environ, PR_BODY_GATE="/nonexistent/gate.py", DOTFILES_DIR="/nonexistent")
        self.assertIsNone(self.bash('gh pr create --title x --body "short"'))

    def test_repo_check_error_is_denied_with_its_output(self):
        self.with_repo_check("#!/usr/bin/env bash\necho boom >&2\nexit 2\n")
        self.assert_denied(self.bash(f'gh pr create --title x --body "{VALID}"'), "boom")

    def test_repo_check_timeout_is_denied_within_5s(self):
        self.with_repo_check("#!/usr/bin/env bash\nsleep 30\n")
        start = time.perf_counter()
        self.assert_denied(self.bash(f'gh pr create --title x --body "{VALID}"'), "timed out")
        self.assertLess(time.perf_counter() - start, 8)

    # Row 6 regressions from the PR #2808 review
    def test_literal_backticks_and_dollar_in_quoted_body_are_checked(self):
        bad = "Closes #1\n\nFixed `ship.sh` for $5.\n\n" + VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f"gh pr create --title fix --body '{bad}'"), "Builder:")
        escaped = bad.replace("`", "\\`").replace("$", "\\$")
        self.assert_denied(self.bash(f'gh pr create --title fix -b "{escaped}"'), "Builder:")
        good = "Fixed `ship.sh` for $5.\n\n```sh\necho $HOME\n```\n" + VALID
        self.assertIsNone(self.bash(f"gh pr create --title fix --body '{good}'"))

    def test_flags_on_a_later_line_do_not_leak_into_gh_pr(self):
        self.with_repo_check()
        self.assertIsNone(self.bash('gh pr edit 123 --title "new"\ngit checkout -b next'))
        self.assertIsNone(self.bash(f'gh pr create --title x --body "{VALID}"\ngit checkout -b next'))
        self.assert_denied(self.bash('gh pr create --title x --body "short"\ngit checkout -b "$BRANCH"'), "Self-check")

    def test_every_gh_pr_command_in_a_chain_is_checked(self):
        self.assert_denied(self.bash('gh pr edit 123 --title "new" && gh pr edit 123 --body "short"'), "Self-check")

    def test_gh_pr_words_outside_command_position_are_ignored(self):
        self.assertIsNone(self.bash("echo gh pr create"))

    def test_heredoc_edge_cases(self):
        self.assert_denied(self.bash("gh pr create --title x --body-file - <<'EOF'\nEOF"), "Self-check")
        bad = "don't\n" + VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f"gh pr create --title x --body-file - <<'PR-BODY'\n{bad}PR-BODY"), "Builder:")
        self.assertIsNone(self.bash(f"gh pr create <<'EOF' --title x --body-file -\n{VALID}EOF"))
        early = "  EOF\n" + VALID
        self.assertIsNone(self.bash(f"gh pr create --title x --body-file - <<'EOF'\n{early}EOF"))

    def test_short_flag_equals_forms_and_short_fill(self):
        self.assert_denied(self.bash('gh pr edit 3 -b="short"'), "Self-check")
        path = os.path.join(self.dir, "valid.md")
        with open(path, "w") as f:
            f.write(VALID)
        self.assertIsNone(self.bash(f"gh pr create --title x -F={path}"))
        self.assertIsNone(self.bash("gh pr create -f"))

    def test_quoted_path_in_cat_substitution_is_read(self):
        path = os.path.join(self.dir, "bad.md")
        with open(path, "w") as f:
            f.write(VALID.replace("agent=claude", "agent=anthropic"))
        self.assert_denied(self.bash(f'gh pr create --title x --body "$(cat "{path}")"'), "Builder:")

    # Row 6 regressions from the second PR #2808 review: << in body text is not a heredoc
    def test_heredoc_marker_inside_quoted_body_is_body_text(self):
        bad = "Closes #1\n\nFixed bitshift 1 << 2 and <<'EOF' docs.\n\n" + VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f'gh pr create --title fix --body "{bad}"'), "Builder:")
        single = bad.replace("<<'EOF'", "<<EOF")
        self.assert_denied(self.bash(f"gh pr create --title fix -b '{single}'"), "Builder:")
        self.assert_denied(self.bash(f"# like <<EOF\ngh pr create --title fix -b '{single}'"), "Builder:")
        tail = VALID.replace("agent=claude", "agent=anthropic") + "1 << 2"
        self.assert_denied(self.bash(f'gh pr create --title fix --body "{tail}"'), "Builder:")

    def test_heredoc_example_in_valid_body_is_not_cut_out(self):
        fence = "\\`\\`\\`"
        good = (f"Closes #1\n\n{fence}sh\ngh pr create --body-file - <<'EOF'\nhello\nEOF\n{fence}\n\n"
                + VALID + "1 << 2")
        self.assertIsNone(self.bash(f'gh pr create --title docs --body "{good}"'))

    def test_placeholder_text_in_body_is_body_text(self):
        bad = "__HEREDOC0__\n" + VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f'gh pr create --title x --body "{bad}"'), "Builder:")

    def test_env_prefix_and_keywords_before_gh_pr_are_checked(self):
        self.assert_denied(self.bash('GH_REPO=a/b gh pr create --title x --body "short"'), "Self-check")
        self.assert_denied(self.bash('if true; then gh pr edit 1 --body "short"; fi'), "Self-check")

    def test_single_quoted_path_in_cat_substitution_is_read(self):
        path = os.path.join(self.dir, "bad.md")
        with open(path, "w") as f:
            f.write(VALID.replace("agent=claude", "agent=anthropic"))
        self.assert_denied(self.bash(f"gh pr create --title x --body \"$(cat '{path}')\""), "Builder:")

    # Row 6 regressions from the PR #2811 review: substitutions, fd redirections, <<\EOF
    def test_command_substitution_in_other_flags_keeps_later_flags(self):
        self.assertIsNone(self.bash(f'gh pr create --head $(git branch --show-current) --title fix --body "{VALID}"'))
        self.assertIsNone(self.bash("gh pr create --head $(git branch --show-current) --fill"))
        self.assertIsNone(self.bash(f'gh pr create --title "$(git log -1 --format="%s (fix)")" --body "{VALID}"'))
        self.assert_denied(self.bash('gh pr edit 123 --title "$(git log -1 --format="%s (fix)")" --body "short"'), "Self-check")
        self.assert_denied(self.bash('gh pr edit 123 --title "`git log -1 --format="%s; x"`" --body "short"'), "Self-check")

    def test_fd_redirections_keep_later_flags(self):
        bad = VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f"gh pr create --title fix --body-file - 2>&1 <<'EOF'\n{bad}EOF"), "Builder:")
        self.assertIsNone(self.bash(f'gh pr create 2>&1 --title fix --body "{VALID}"'))
        self.assert_denied(self.bash('gh pr edit 1 &>/dev/null --body "short"'), "Self-check")

    def test_backslash_quoted_heredoc(self):
        self.assertIsNone(self.bash(f"gh pr create --title fix --body-file - <<\\EOF\n{VALID}EOF"))
        bad = VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f"gh pr create --title fix --body-file - <<\\EOF\n{bad}EOF"), "Builder:")
        self.assertIsNone(self.bash('cat <<\\EOF\ngh pr create --title x --body "short"\nEOF'))

    def test_two_heredocs_on_one_line(self):
        bad = VALID.replace("agent=claude", "agent=anthropic")
        self.assert_denied(self.bash(f"cat <<A >x; gh pr create --title fix --body-file - <<B\nhello\nA\n{bad}B"), "Builder:")

    def test_flag_values_are_not_read_as_flags(self):
        self.assertIsNone(self.bash("gh pr edit 123 --title -b --add-label bug"))

    def test_attached_short_flags_and_ansi_c_quotes(self):
        self.assert_denied(self.bash('gh pr edit 1 -b"short"'), "Self-check")
        bad = VALID.replace("agent=claude", "agent=anthropic").replace("\n", "\\n")
        self.assert_denied(self.bash(f"gh pr create --title x --body $'{bad}'"), "Builder:")

    def test_non_utf8_repo_check_output_denies(self):
        self.with_repo_check("#!/usr/bin/env bash\nprintf 'bad \\377 byte\\n'\nexit 1\n")
        self.assert_denied(self.bash(f'gh pr create --title x --body "{VALID}"'), "bad")

    def test_hook_is_executable(self):
        self.assertTrue(os.access(HOOK, os.X_OK))

    def test_broken_gate_denies(self):
        path = os.path.join(self.dir, "gate")
        with open(path, "w") as f:
            f.write("raise RuntimeError('broken')\n")
        self.env = dict(os.environ, PR_BODY_GATE=path)
        self.assert_denied(self.bash(f'gh pr create --title x --body "{VALID}"'), "pr-body-gate.py failed")

    # Row 3: dashes as punctuation in markdown
    def elsewhere(self):
        path = tempfile.mkdtemp(prefix="elsewhere-")
        self.addCleanup(shutil.rmtree, path, ignore_errors=True)
        return path

    def write_md(self, content, name="notes.md"):
        return self.run_hook("PostToolUse", "Write", {"file_path": os.path.join(self.dir, name), "content": content})

    def test_em_dash_between_words_warns_with_line(self):
        result = self.write_md("# T\n\nThis is fine — mostly.\n")
        self.assertIn("line 3", result["additionalContext"])

    def test_spaced_hyphen_and_en_dash_warn(self):
        self.assertIsNotNone(self.write_md("one - two\n"))
        self.assertIsNotNone(self.write_md("one – two\n"))

    def test_list_item_hyphen_is_not_a_dash(self):
        self.assertIsNone(self.write_md("- foo\n- bar baz\n  - nested\n"))

    def test_compound_hyphen_and_rule_are_not_dashes(self):
        self.assertIsNone(self.write_md("A well-known fix\n\n---\n\nnext\n"))

    def test_dash_in_code_block_or_inline_code_is_skipped(self):
        self.assertIsNone(self.write_md("```\nrun a - b\n```\nUse `a - b` here\n"))

    def test_dash_in_non_markdown_file_is_skipped(self):
        self.assertIsNone(self.write_md("a — b\n", name="x.txt"))

    def test_edit_checks_only_new_text(self):
        path = os.path.join(self.dir, "e.md")
        with open(path, "w") as f:
            f.write("old — dash\nnew line\n")
        result = self.run_hook("PostToolUse", "Edit", {"file_path": path, "old_string": "new line", "new_string": "fresh line"})
        self.assertIsNone(result)

    # Row 4: AGENTS.md length
    def test_agents_md_over_200_lines_warns_with_count(self):
        result = self.write_md("x\n" * 201, name="AGENTS.md")
        self.assertIn("201", result["additionalContext"])

    def test_agents_md_at_200_lines_is_allowed(self):
        self.assertIsNone(self.write_md("x\n" * 200, name="AGENTS.md"))

    def test_other_md_over_200_lines_is_allowed(self):
        self.assertIsNone(self.write_md("x\n" * 300, name="guide.md"))

    def test_edit_to_long_agents_md_warns(self):
        path = os.path.join(self.dir, "AGENTS.md")
        with open(path, "w") as f:
            f.write("x\n" * 250)
        result = self.run_hook("PostToolUse", "Edit", {"file_path": path, "old_string": "x", "new_string": "y"})
        self.assertIn("250", result["additionalContext"])

    def test_relative_agents_md_resolves_against_payload_cwd(self):
        with open(os.path.join(self.dir, "AGENTS.md"), "w") as f:
            f.write("x\n" * 205)
        result = self.run_hook("PostToolUse", "Edit", {"file_path": "AGENTS.md", "old_string": "x", "new_string": "y"},
                               process_cwd=self.elsewhere())
        self.assertIn("205", result["additionalContext"])

    # Row 3 with Edit: a dash is judged by its place in the whole file, not in new_string alone
    def test_edit_inside_open_fence_with_spaced_dash_is_allowed(self):
        path = os.path.join(self.dir, "fenced.md")
        with open(path, "w") as f:
            f.write("# T\n\n```\nx = a - b\n```\n")
        self.assertIsNone(self.run_hook("PostToolUse", "Edit", {"file_path": path, "old_string": "x = 1", "new_string": "x = a - b"}))

    def test_edit_outside_fence_with_spaced_dash_warns(self):
        path = os.path.join(self.dir, "plain.md")
        with open(path, "w") as f:
            f.write("# T\n\n```\ncode\n```\n\nfoo a - b\n")
        result = self.run_hook("PostToolUse", "Edit", {"file_path": path, "old_string": "foo", "new_string": "foo a - b"})
        self.assertIn("line 7", result["additionalContext"])

    def test_edit_ending_in_newline_does_not_flag_the_next_line(self):
        path = os.path.join(self.dir, "newline.md")
        with open(path, "w") as f:
            f.write("# T\n\nedited\nuntouched - dash\n")
        self.assertIsNone(self.run_hook("PostToolUse", "Edit", {"file_path": path, "old_string": "x", "new_string": "edited\n"}))

    def test_edit_without_dash_on_line_that_already_has_one_is_allowed(self):
        path = os.path.join(self.dir, "sameline.md")
        with open(path, "w") as f:
            f.write("# T\n\nold - dash fresh\n")
        self.assertIsNone(self.run_hook("PostToolUse", "Edit", {"file_path": path, "old_string": "x", "new_string": "fresh"}))

    # Row 5: CHANGELOG.md
    def test_changelog_edit_denied_when_fragments_dir_exists(self):
        os.mkdir(os.path.join(self.dir, "changelog.d"))
        result = self.run_hook("PreToolUse", "Edit", {"file_path": os.path.join(self.dir, "CHANGELOG.md"), "old_string": "a", "new_string": "b"})
        self.assert_denied(result, "changelog.d")

    def test_relative_changelog_path_resolves_against_payload_cwd(self):
        os.mkdir(os.path.join(self.dir, "changelog.d"))
        result = self.run_hook("PreToolUse", "Edit", {"file_path": "CHANGELOG.md", "old_string": "a", "new_string": "b"},
                               process_cwd=self.elsewhere())
        self.assert_denied(result, "changelog.d")

    def test_changelog_edit_allowed_without_fragments_dir(self):
        result = self.run_hook("PreToolUse", "Write", {"file_path": os.path.join(self.dir, "CHANGELOG.md"), "content": "x"})
        self.assertIsNone(result)

    def test_fragment_write_is_allowed(self):
        os.mkdir(os.path.join(self.dir, "changelog.d"))
        result = self.run_hook("PreToolUse", "Write", {"file_path": os.path.join(self.dir, "changelog.d", "1-x.md"), "content": "x"})
        self.assertIsNone(result)

    # Wiring and speed
    def test_settings_register_the_hook_once_per_event(self):
        with open(SETTINGS) as f:
            hooks = json.load(f)["hooks"]
        for event in ("PreToolUse", "PostToolUse"):
            count = sum("rule-checks.py" in h["command"] for g in hooks[event] for h in g["hooks"])
            self.assertEqual(count, 1, event)

    def test_hook_adds_under_100ms(self):
        payload = json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": "ls"}})
        runs = []
        for _ in range(5):
            start = time.perf_counter()
            subprocess.run([sys.executable, HOOK], input=payload, text=True, capture_output=True, timeout=20)
            runs.append(time.perf_counter() - start)
        self.assertLess(min(runs), 0.1)

    # Issue intake & PM gate (#3668, decision 2A)
    def make_transcript(self, text, name="transcript.jsonl"):
        path = os.path.join(self.dir, name)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
        return path

    def bash_with(self, command, transcript=None, extra_env=None):
        payload = {"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.dir}
        if transcript:
            payload["transcript_path"] = transcript
        env = dict(self.env)
        env.pop("WORKER_ROLE", None)
        if extra_env:
            env.update(extra_env)
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True,
                             capture_output=True, timeout=20, env=env)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)["hookSpecificOutput"] if out.stdout.strip() else None

    def test_issue_create_2a_non_coordinator_only_needs_triage(self):
        pm_t = self.make_transcript("You are a dispatched worker.\nWorker role: architect-pm\nTriage issues.", "pm.jsonl")
        good_body = "Cause: user-bug\nEvidence: repro at web/src/app.ts:10\n"
        # Non-coordinator with needs-triage and valid Cause/Evidence is allowed
        self.assertIsNone(self.bash_with(f'gh issue create --title "bug" --label P1 --label needs-triage --body "{good_body}"', transcript=pm_t))
        # Non-coordinator attempting ready-for-agent, owner, blocked, tracking, or status:進行中 is denied
        for lbl in ("ready-for-agent", "owner", "blocked", "tracking", "status:進行中"):
            with self.subTest(label=lbl):
                res = self.bash_with(f'gh issue create --title "bug" --label P1 --label {lbl} --body "{good_body}"', transcript=pm_t)
                self.assert_denied(res, "needs-triage")
        # Spoofing WORKER_ROLE=coordinator does NOT override transcript Worker role stamp
        res_spoof = self.bash_with(
            f'gh issue create --title "bug" --label P1 --label ready-for-agent --body "{good_body}"',
            transcript=pm_t,
            extra_env={"WORKER_ROLE": "coordinator"},
        )
        self.assert_denied(res_spoof, "needs-triage")

    def test_issue_create_coordinator_can_pass_canonical_states_and_requires_cause_evidence(self):
        coord_t = self.make_transcript("Otherwise you are the coordinator. Follow ~/.claude/agents/elon.md\n/elon watch", "coord.jsonl")
        good_body = "Cause: incident\nEvidence: CI run #123 failed\n"
        for lbl in ("needs-triage", "ready-for-agent", "owner", "blocked", "tracking", "status:進行中"):
            with self.subTest(label=lbl):
                self.assertIsNone(self.bash_with(f'gh issue create --title "inc" --label P0 --label {lbl} --body "{good_body}"', transcript=coord_t))
        # Retired state labels are no longer accepted as valid status labels
        for retired in ("ready-for-human", "needs-owner", "needs-elon", "deferred", "status:接下來"):
            with self.subTest(retired=retired):
                res = self.bash_with(f'gh issue create --title "inc" --label P1 --label {retired} --body "{good_body}"', transcript=coord_t)
                self.assert_denied(res, "status")
        # Missing Cause/Evidence denied even for coordinator
        res_no_cause = self.bash_with('gh issue create --title "inc" --label P1 --label ready-for-agent --body "broken"', transcript=coord_t)
        self.assert_denied(res_no_cause, "Cause:")

    def test_issue_create_rejects_review_note_evidence_for_non_coordinator(self):
        pm_t = self.make_transcript("You are a dispatched worker.\nWorker role: architect-pm\n", "pm-rn.jsonl")
        body = "Cause: user-bug\nEvidence: Review: PASS note on PR #123\n"
        res = self.bash_with(f'gh issue create --title "bug" --label P2 --label needs-triage --body "{body}"', transcript=pm_t)
        self.assert_denied(res, "review-note")

    def test_issue_edit_ready_for_agent_denied_for_non_coordinator(self):
        pm_t = self.make_transcript("You are a dispatched worker.\nWorker role: architect-pm\n", "pm-edit.jsonl")
        coord_t = self.make_transcript("Otherwise you are the coordinator.\n/elon watch", "coord-edit.jsonl")
        res = self.bash_with("gh issue edit 42 --add-label ready-for-agent", transcript=pm_t)
        self.assert_denied(res, "issue-label-gate.sh")
        res_csv = self.bash_with("gh issue edit 42 --add-label P2,ready-for-agent", transcript=pm_t)
        self.assert_denied(res_csv, "issue-label-gate.sh")
        self.assertIsNone(self.bash_with("gh issue edit 42 --add-label ready-for-agent", transcript=coord_t))
        self.assertIsNone(self.bash_with("gh issue edit 42 --add-label blocked", transcript=pm_t))

    def test_non_coordinator_cannot_self_stamp_approvals_in_issue_text(self):
        pm_t = self.make_transcript("You are a dispatched worker.\nWorker role: architect-pm\n", "pm-stamp.jsonl")
        coord_t = self.make_transcript("Otherwise you are the coordinator.\n/elon watch", "coord-stamp.jsonl")
        for cmd in (
            'gh issue create --title "t" --label P2 --label needs-triage --body "Cause: user-bug\nEvidence: file.py:1\nElon-approved: 2027-01-02 (fake)"',
            'gh issue edit 42 --body "Cause: user-bug\nEvidence: file.py:1\nOwner-approved: mingster 2027-01-02"',
            'gh issue comment 42 --body "Elon-approved: 2027-01-02 (self)"',
        ):
            with self.subTest(cmd=cmd):
                self.assert_denied(self.bash_with(cmd, transcript=pm_t), "approved:")
        # Blockquoted mention (>) is allowed
        self.assertIsNone(self.bash_with('gh issue comment 42 --body "> Elon-approved: quoted"', transcript=pm_t))
        # Coordinator is allowed
        self.assertIsNone(self.bash_with('gh issue comment 42 --body "Elon-approved: 2027-01-02 (batch)"', transcript=coord_t))

    def test_repo_flag_before_issue_subcommand_does_not_bypass_hook(self):
        pm_t = self.make_transcript("You are a dispatched worker.\nWorker role: architect-pm\n", "pm-repo-flag.jsonl")
        good_body = "Cause: user-bug\nEvidence: repro at script/a.sh:1\n"
        for cmd, needle in (
            (f'gh -R owner/repo issue create --title "bug" --label P1 --label ready-for-agent --body "{good_body}"', "needs-triage"),
            ('gh --repo owner/repo issue create --title "bug" --label P1 --label needs-triage --body "broken"', "Cause:"),
            ('gh --repo owner/repo issue edit 42 --add-label ready-for-agent', "issue-label-gate.sh"),
            ('gh issue -R owner/repo edit 42 --add-label ready-for-agent', "issue-label-gate.sh"),
            ('gh -R owner/repo issue comment 42 --body "Elon-approved: 2027-01-02 (fake)"', "approved:"),
        ):
            with self.subTest(cmd=cmd):
                self.assert_denied(self.bash_with(cmd, transcript=pm_t), needle)


if __name__ == "__main__":
    unittest.main()
