"""Tests for .claude/hooks/guard-bash.py: git commit, push, merge, host window and shell indirection rules (#2925).

Run: python3 -m unittest discover -s templates/agent-team/.claude/hooks/tests -p test_guard_bash_git.py
The shared GuardTest base lives in test_guard_bash.py, which has to import on its own.
"""
import importlib.util
import io
import json
import os
import subprocess
import sys
import time
import unittest
from unittest import mock

from test_guard_bash import GuardTest, HOOK
from tmpdir_leak import setUpModule, tearDownModule


class AdminMerge(GuardTest):
    """gh pr merge --admin runs only inside the owner's `merge` window (any PR, any repo)."""
    MERGES = ("gh pr merge 12 --admin", "gh pr merge --admin --merge 12", "gh pr merge 12 --merge --admin -R a/b",
              "gh pr merge --repo a/b 7 --admin=true", "gh -R a/b pr merge 7 --admin", "cd /tmp && gh pr merge 3 --admin")

    def setUp(self):
        super().setUp()
        self.approval = os.path.join(self.home, "approval.json")
        self.extra_env = {"GUARD_APPROVAL_FILE": self.approval}

    def approve(self, scope, expires_in=1800):
        now = int(time.time())
        with open(self.approval, "w") as f:
            json.dump({"scope": scope, "target": None, "created_at": now, "expires_at": now + expires_in}, f)

    def test_no_record_denied(self):
        for command in self.MERGES:
            with self.subTest(command=command):
                self.assertDenied(command, "bin/owner-approve.sh merge")

    def test_expired_record_denied(self):
        self.approve("merge", expires_in=-5)
        for command in self.MERGES:
            with self.subTest(command=command):
                self.assertDenied(command, "expired")

    def test_other_scope_denied(self):
        self.approve("host")
        self.assertDenied("gh pr merge 12 --admin", "bin/owner-approve.sh merge")

    def test_live_record_allows_any_pr(self):
        self.approve("merge")
        for command in self.MERGES:
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_hours_window_allowed_up_to_24_hours(self):
        self.approve("merge", expires_in=8 * 3600)
        self.assertAllowed("gh pr merge 12 --admin")
        self.approve("merge", expires_in=25 * 3600)
        self.assertDenied("gh pr merge 12 --admin", "longer window")

    def test_long_window_only_for_merge(self):
        self.approve("host", expires_in=8 * 3600)
        self.assertDenied("gh pr merge 1 --admin", "bin/owner-approve.sh merge")
        self.approve("promote", expires_in=8 * 3600)
        self.assertDenied("gh pr merge 1 --admin", "longer window")

    def test_plain_merge_needs_no_record(self):
        self.assertAllowed("gh pr view 12 --json state")
        for command in ("gh pr merge 12 --merge", "gh pr merge 12 --auto --merge"):
            with self.subTest(command=command):
                self.assertDenied(command, "ship.sh")



class HostWindow(GuardTest):
    """`host <hours>` opens a host access window of up to 336 hours; no other scope but merge gets more than 30 minutes."""
    SSH = "ssh prod.example rm -rf /x"

    def setUp(self):
        super().setUp()
        cfg = os.path.join(self.home, "guard-config.json")
        with open(cfg, "w") as f:
            json.dump({"production_hosts": ["prod.example"]}, f)
        self.approval = os.path.join(self.home, "approval.json")
        self.extra_env = {"GUARD_CONFIG": cfg, "GUARD_APPROVAL_FILE": self.approval}

    def approve(self, scope, expires_in):
        now = int(time.time())
        with open(self.approval, "w") as f:
            json.dump({"scope": scope, "target": None, "created_at": now, "expires_at": now + expires_in}, f)

    def test_300_hour_host_record_allows_host_ssh(self):
        self.approve("host", 300 * 3600)
        self.assertAllowed(self.SSH)

    def test_300_hour_promote_record_is_ignored(self):
        self.approve("promote", 300 * 3600)
        self.assertDenied(self.SSH, "longer window")

    def test_337_hour_host_record_is_ignored(self):
        self.approve("host", 337 * 3600)
        self.assertDenied(self.SSH, "longer window")


class HostCheckInsideKeywordSegments(GuardTest):
    """ssh to a production host is host-checked after do, then, else, elif, !, time and a backslash newline (#1810)."""
    SSH = "ssh prod.example rm -rf /x"

    def setUp(self):
        super().setUp()
        cfg = os.path.join(self.home, "guard-config.json")
        with open(cfg, "w") as f:
            json.dump({"production_hosts": ["prod.example"]}, f)
        self.extra_env = {"GUARD_CONFIG": cfg, "GUARD_APPROVAL_FILE": os.path.join(self.home, "none.json")}

    def test_ssh_after_a_keyword_is_denied(self):
        s = self.SSH
        for command in (
                f"for h in prod.example; do {s}; done",
                f"for h in a; do ({s}); done",
                f"for h in a; do {{ {s}; }}; done",
                f"for h in a; do\\\n {s}; done",
                f"for h in a; do \\\n{s}; done",
                f"for h in a; do time ({s}); done",
                f"for h in a; do time -p {s}; done",
                f"if true; then ({s}); fi",
                f"if true; then {s}; fi",
                f"if false; then true; else {s}; fi",
                f"if false; then true; elif true; then {s}; fi",
                f"! ({s})",
                f"! {s}",
                f"time {s}",
                f"if true; then time ({s}); fi",
                f"for h in a; do ! ({s}); done"):
            with self.subTest(command=command):
                self.assertDenied(command, "production host")

    def test_a_variable_host_after_a_keyword_is_refused_as_not_plain(self):
        for command in ("for h in prod.example; do ssh $h rm -rf /x; done",
                        "for h in $(cat /tmp/hosts); do ssh $h uptime; done",
                        "if true; then ssh $h uptime; fi"):
            with self.subTest(command=command):
                self.assertDenied(command, "not a plain host name")

    def test_backslash_newline_joins_a_split_word(self):
        self.assertDenied("ss\\\nh prod.example rm -rf /x", "production host")
        self.assertDenied("ssh pr\\\nod.example rm -rf /x", "production host")

    def test_plain_commands_in_keyword_segments_stay_allowed(self):
        for command in ("for h in a b; do echo $h; done", "if true; then echo ok; else echo no; fi",
                        "time ls", "! false", "echo 'do (x)' 'then {y}'", "ssh blue uptime"):
            with self.subTest(command=command):
                self.assertAllowed(command)


class ShellIndirection(GuardTest):
    """A command fed to a shell or interpreter indirectly is gated like the direct command (#872)."""
    GATED = ("gh pr merge 3 --admin", "git push origin HEAD:production", "ssh prod.example rm -rf /x")
    SHAPES = ("echo '{c}' | sh", "echo '{c}' | bash", "echo '{c}' | zsh", "printf '{c}' | sh", "printf '%s' '{c}' | bash -s",
              "echo '{c}' | /bin/sh -", "echo '{c}' | env sh", "echo '{c}' | bash -o pipefail", "sh <<< '{c}'", "bash <<<'{c}'",
              "bash <<'X'\n# don't\n{c}\nX", "bash -c \"$(echo '{c}')\"", "sh -c \"`echo {c}`\"", "zsh -c \"$(printf '{c}')\"",
              "bash -c 'echo \"{c}\" | sh'", "python3 -c \"import os; os.system('{c}')\"",
              "python3 -c \"import subprocess; subprocess.run('{c}', shell=True)\"", "echo \"import os; os.system('{c}')\" | python3",
              "perl -e 'system(\"{c}\")'", "node -p \"require('child_process').execSync('{c}')\"",
              "node -e \"require('child_process').execSync('{c}')\"")

    def setUp(self):
        super().setUp()
        cfg = os.path.join(self.home, "guard-config.json")
        with open(cfg, "w") as f:
            json.dump({"stage_branches": ["production"], "production_hosts": ["prod.example"]}, f)
        self.extra_env = {"GUARD_CONFIG": cfg, "GUARD_APPROVAL_FILE": os.path.join(self.home, "approval.json")}

    def test_direct_commands_denied(self):
        for command in self.GATED:
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_indirect_shapes_denied(self):
        for gated in self.GATED:
            for shape in self.SHAPES:
                command = shape.format(c=gated)
                with self.subTest(command=command):
                    self.assertDenied(command)

    def _module(self):
        spec = importlib.util.spec_from_file_location("guard_bash_stdin_body", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_python_stdin_body_is_proven_only_for_the_allowlisted_form(self):
        body = self._module().proven_python_stdin_body
        proven = {"python3 - <<'PY'\nprint(1)\nPY": "print(1)",
                  "python3 <<'PY'\nprint(1)\nPY\n\n": "print(1)",
                  "python3 - /tmp/a.json <<'PY'\nprint(1)\nPY": "print(1)",
                  "find . -name '*.json' -exec stat -f %z {} + > s.txt\npython3 - <<'PY'\nprint(1)\nPY": "print(1)",
                  "find . -exec stat {} \\; | python3 - <<'PY'\nprint(1)\nPY": "print(1)"}
        for command, expected in proven.items():
            with self.subTest(command=command):
                self.assertEqual(body(command), expected)
        for command in ("echo hi\npython3 - <<'PY'\nprint(1)\nPY", "python3 - <<PY\nprint(1)\nPY",
                        "python3 -I - <<'PY'\nprint(1)\nPY", "python3 - $(x) <<'PY'\nprint(1)\nPY",
                        "python3 - <<'PY'\nprint(1)\nPY\nls", "python3 - <<'PY'\nprint(1)", "python3 - <<'PY'\r\nPY",
                        "python - <<'PY'\nprint(1)\nPY", "find . -exec bash x {} +\npython3 - <<'PY'\nPY",
                        "find . -exec stat {} + -exec bash x {} +\npython3 - <<'PY'\nPY",
                        "find . '-exec' bash x {} + -exec stat {} +\npython3 - <<'PY'\nPY",
                        "find . -delete -exec stat {} +\npython3 - <<'PY'\nPY", "find * -exec stat {} +\npython3 - <<'PY'\nPY",
                        "find . -exec stat {} + > $(x)\npython3 - <<'PY'\nPY"):
            with self.subTest(command=command):
                self.assertIsNone(body(command))

    def test_an_error_in_the_stdin_body_check_scans_the_whole_command(self):
        mod = self._module()
        with mock.patch.object(mod, "_PYTHON_STDIN", mock.Mock(match=mock.Mock(side_effect=RuntimeError("boom")))):
            self.assertIsNone(mod.proven_python_stdin_body("python3 - <<'PY'\nprint(1)\nPY"))
        mod.RAW_COMMAND = mod.CODE_COMMAND = "find . -exec stat {} + > s.txt\npython3 - <<'PY'\nprint(1)\nPY"
        mod.INDIRECT.clear()
        with mock.patch.object(mod, "proven_python_stdin_body", return_value=None):
            mod.check_indirection("python3", ["-"])
        self.assertTrue(mod.INDIRECT)

    def test_normal_use_allowed(self):
        for command in ("bash script.sh", "echo hi | bash script.sh", "sh -x script.sh < input.txt", "bash script.sh <<< data",
                        "sh < script.sh", "bash -c 'cd $(git rev-parse --show-toplevel) && ls'", "bash -c 'echo hi'",
                        "python3 -c 'import json; print(json.dumps({}))'", "echo '{}' | python3 -m json.tool",
                        "python3 script.py", "echo '{}' | python3 -c 'import json,sys; print(json.load(sys.stdin))'",
                        "printf 'a\\nb\\n' | sort", "which sh bash", "git log --grep subprocess"):
            with self.subTest(command=command):
                self.assertAllowed(command)


class ChainedRepo(GuardTest):
    """A throwaway git repo in the temp home, with the hook run from inside it (#2023).
    P is a protected file and U an unprotected one, both committed and then modified, unstaged."""
    P = "docs/intent/a/intent.md"
    U = "src/app.txt"
    M = "-m tweak"

    def setUp(self):
        super().setUp()
        self.repo = os.path.join(self.home, "repo")
        os.makedirs(self.repo)
        self.git("init", "-q")
        self.git("config", "user.email", "t@example.invalid")
        self.git("config", "user.name", "t")
        self.git("config", "commit.gpgsign", "false")
        for rel in (self.P, self.U):
            self.write(rel, "old\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "init")
        for rel in (self.P, self.U):
            self.write(rel, "new\n")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.repo, check=True, capture_output=True)

    def write(self, rel, text="x\n"):
        path = os.path.join(self.repo, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def bash(self, command):
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.repo}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True, capture_output=True,
                             env=dict(os.environ, HOME=self.home), cwd=self.repo, timeout=20)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"] if out.stdout.strip() else None

    def assertGated(self, command):
        return self.assertDenied(command, "Owner-approved:")

    def assertRefused(self, command):
        return self.assertDenied(command, "the guard cannot read it with certainty")

    def assertNotCommitDenied(self, command):
        reason = self.bash(command)
        self.assertFalse(reason and ("Owner-approved:" in reason or "cannot read it with certainty" in reason),
                         f"{command}: {reason}")

    def run_main_with(self, command, name, error):
        """Run the hook in process with `name` patched to raise, and return its deny reason."""
        spec = importlib.util.spec_from_file_location(f"guard_bash_inject_{name}", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.repo})
        buf = io.StringIO()
        with mock.patch.object(mod, name, side_effect=error), mock.patch.dict(os.environ, {"HOME": self.home}), \
                mock.patch("sys.stdin", io.StringIO(payload)), mock.patch("sys.stdout", buf):
            with self.assertRaises(SystemExit):
                mod.main()
        out = json.loads(buf.getvalue())["hookSpecificOutput"]
        self.assertEqual(out["permissionDecision"], "deny")
        return out["permissionDecisionReason"]


P, U, M = ChainedRepo.P, ChainedRepo.U, ChainedRepo.M
TRAILER = '-m "tweak" -m "Owner-approved: mingster 2026-11-28"'

# Plain commands that stage P: denied by the staged path check (#2023).
PLAIN_GATED = {
    "add_protected": f"git add {P} && git commit {M}",
    "stage_protected": f"git stage {P} && git commit {M}",
    "add_all": f"git add -A && git commit {M}",
    "add_dot": f"git add . && git commit {M}",
    "add_folder": f"git add docs && git commit {M}",
    "cd_add_all": f"cd docs && git add -A && git commit {M}",
    "git_dash_c_add_all": f"git -C docs add -A && git commit {M}",
    "variable_path": f'f={P}; git add "$f" && git commit {M}',
    "magic_slash": f"git add ':/{P}' && git commit {M}",
    "magic_top": f"git add ':(top){P}' && git commit {M}",
    "quoted_glob": f"git add 'docs/intent/*/*.md' && git commit {M}",
    "commit_all": f"git commit -a {M}",
    "commit_path_operand": f"git commit {M} {P}",
    "commit_o_flag": f"git commit -o {M} {P}",
    "commit_i_flag": f"git commit -i {M} {P}",
    "commit_only_flag": f"git commit --only {M} {P}",
    "commit_include_flag": f"git commit --include {M} {P}",
    "dollar_commit_word": f"git add {U} && git commit $FLAGS {M}",
    "add_piped": f"git add {P} | cat && git commit {M}",
}

# Not plain, and the trigger fires: refused with the step 3 message, trailer or not.
REFUSED = {
    "F1_2_variable_folder": f'd=.; git -C "$d" commit -a {M}',
    "F1_2_cd_variable": f'cd "$REPO" && git commit -a {M}',
    "F1_3_shell_c_default": f'CMD="git commit -m tweak"; git add {P} && bash -c "${{CMD:-"true"}}"',
    "F1_3_built_verb": f'verb=commit; git add {P} && git $verb -m "${{MSG:-"tweak"}}"',
    "F1_3_quoted_program": f'"g"it add {P} && "g"it commit {M}',
    "F1_3_backslash_program": f"g\\it add {P} && g\\it commit {M}",
    "F1_1_subshell_cd": f"cd docs && (cd ..) && git add agents/team-facts.md && git commit {M}",
    "F1_4_if_subshell_add": f"if (git add {P}); then git commit {M}; fi",
    "F2_4_if_subshell_commit": f"git add {P} && if (git commit {M}); then :; fi",
    "F1_4_xargs_n": f"echo {P} | xargs -n 1 git add && git commit {M}",
    "F1_4_xargs_i": f"echo {P} | xargs -I {{}} git add {{}} && git commit {M}",
    "F1_4_nice": f"nice -n 5 git add {P} && git commit {M}",
    "F2_4_timeout": f"timeout -k 5 10 git add {P} && git commit {M}",
    "F2_4_env_chdir": f"env -C docs/agents git add team-facts.md && git commit {M}",
    "F1_5_variable_program": f"CMD=git; git add {P} && /usr/bin/$CMD commit {M}",
    "F1_5_glued_variable_folder": f'git add {P} && git -C"$d" commit {M}',
    "F1_5_glued_folder": f"git -Cdocs add agents/team-facts.md && git -Cdocs commit {M}",
    "F2_1_continuation": f"g\\\nit add {P} && g\\\nit commit {M}",
    "F2_1_ansi_c_program": f"$'\\x67it' add {P} && $'\\x67it' commit {M}",
    "F2_1_continuation_unclosed": f'git add {P} && git com\\\nmit -m "unclosed',
    "F2_2_built_verbs": f"a=add; c=commit; git $a {P} && git $c {M}",
    "F2_2_built_verb_lone_commit": f"c=commit; git $c -a {M}",
    "F2_2_eval": f"cmd='git add {P} && git commit -m tweak'; eval \"$cmd\"",
    "F2_2_bash_c_variable": f"cmd='git add {P} && git commit -m tweak'; bash -c \"$cmd\"",
    "F2_3_brace_in_subshell": f"cd docs && (echo ${{x}}; cd ..) && git add agents/team-facts.md && git commit {M}",
    "F2_6_built_program": f"g=g; ${{g}}it add {P} && ${{g}}it commit {M}",
    "F2_6_function": f"c() {{ git commit {M}; }}; git add {P} && c",
    "F2_7_nested_substitution": f'z=$(cd "$X" && y=$(git add {U}; git commit {M}))',
    "F2_8_shell_c_positional": f"bash -c 'echo \"$1\" && git add {P} && git commit {M}' _ 'x\" #\"'",
    "sh_c_commit": f"git add {P} && sh -c 'git commit {M}'",
    "bash_c_add": f"bash -c 'git add {U}' && git commit {M}",
    "quoted_tool": f'git add {U} && "$HOME/bin/tool" && git commit {M}',
    "lone_ampersand": f"git add {U} && git commit {M} &",
    "git_dir_assignment": f"GIT_DIR=.git git commit {M}",
    "git_config_override": f"git -c core.hooksPath=/dev/null commit {M}",
    "trailer_does_not_lift": f"git add {P} && git commit {TRAILER} | tee $(mktemp)",
    "newline_between_steps": f"git add {P}\ngit commit {M}",
    # #2030: these stage or move P without `git add`, so the staged check cannot see them. Refused, not let through.
    "git_rm_cached": f"git rm -q --cached {P} && git commit {M}",
    "git_rm_worktree": f"git rm -q {P} && git commit {M}",
    "git_mv": f"git mv {P} docs/moved.md && git commit {M}",
    "git_apply_cached": f"git apply --cached x.patch && git commit {M}",
    "git_update_index": f"git update-index --add {P} && git commit {M}",
    "sudo_u_chained_add": f"sudo -u root git add {P} && git commit {M}",
    "newline_in_message": f'git add {U} && git commit -m "tweak\n\nbody"',
    "heredoc_to_a_non_text_sink": f"sort <<'EOF'\ngit add {P} && git commit {M}\nEOF",
    # Cold review of 10f68dc: a folder missing at hook time, `${` in a masked value, a misread quote.
    "tilde_plus_cd": f"cd ~+ && git add {P} && git commit {M}",
    "tilde_plus_dash_c": f"git -C ~+ add {P} && git commit {M}",
    "folder_made_first": f"mkdir sub && git -C sub add ../{P} && git commit {M}",
    "brace_hides_gh_segment": f"echo \"${{x:-\"; gh --body '}}\" && git add {P} && git commit {M} #'",
    "brace_in_gh_value": f"gh issue comment 1 --body \"${{x:-\" --title '}}\" && git add {P} && git commit {M} #'",
    "brace_quote_hides_continuation": f"echo \"${{x:-\"'\"}}\" && git add {P} && git com\\\nmit {M} #'",
    "brace_quote_hides_ansi_c": f"echo \"${{x:-\"'\"}}\" && git add {P} && $'\\x67it' $'\\x63ommit' {M} #'",
    "case_hides_continuation": f"echo \"$(case x in a) echo '\"' ;; esac; git add {P} && git com\\\nmit {M})\"",
    # The mask ends at the first delimiter line, as bash does; commands after it are not masked away.
    "heredoc_runs_past_delimiter_gh": (f"gh issue comment 1 --body \"$(cat <<'EOF'\nx\nEOF\ngit add {P} && "
                                       "git commit -m tweak\ncat <<'EOF'\nEOF\n)\""),
    "heredoc_runs_past_delimiter_git": (f"git commit -m \"$(cat <<'EOF'\nx\nEOF\ngit add {P} && "
                                        "git commit -m tweak\ncat <<'EOF'\nEOF\n)\""),
}

# Allowed with P modified and unstaged.
ALLOWED = {
    "trailer": f"git add {P} && git commit {TRAILER}",
    "add_unprotected": f"git add {U} && git commit {M}",
    "F1_1_cd_unprotected": f"cd src && git add app.txt && git commit {M}",
    "dash_c_unprotected": f"git -C src add app.txt && git -C src commit {M}",
    "braces_in_message": f'git add {U} && git commit -m "fix(guard): handle {{a,b}} and [x]"',
    "heredoc_message": (f"git add {U} && git commit -m \"$(cat <<'EOF'\nbody with `backticks`, $(x), eval and the "
                        "words git commit\nEOF\n)\""),
    "redirects": f"git status; git add {U} && git commit {M} > /dev/null 2>&1",
    "log_variable": "git log $B | head -5",
    "log_grep_commit": "git log --oneline --grep commit | head",
    "for_loop": 'for f in $(git diff --name-only); do echo "$f"; done',
    "diff_substitution": "git diff $(git merge-base HEAD origin/main) | head",
    "gh_comment": 'gh issue comment 1 --body "run \\`git commit\\` separately"',
    "orca_send": 'orca orchestration send --to x --subject done --body "ran git add and git commit" --json',
    "gh_heredoc": "gh pr create --title x --body \"$(cat <<'EOF'\ngit commit && eval $(x)\nEOF\n)\"",
    "npm_ls": "npm test && ls -la | grep x",
    "echo_date": 'echo "$(date)"',
    "bash_c_echo": "bash -c 'echo hi'",
}
# Allowed with U staged beforehand and P modified and unstaged.
ALLOWED_U_STAGED = {
    "message_names_eval": 'git commit -m "fix bash -c and eval handling"',
    "add_after_commit": f"git commit {M} && git add {P}",
    "echo_add_text": f"echo 'git add {P}' && git commit {M}",
    "heredoc_file_message": "git commit -F - <<'EOF'\nfix: git commit and eval in the body\nEOF",
}


def _table_tests(table, check, stage_u=False):
    def make(command):
        def test(self):
            if stage_u:
                self.git("add", self.U)
            check(self, command)
        return test
    return {f"test_{key}": make(command) for key, command in table.items()}


ChainedPlainGate = type("ChainedPlainGate", (ChainedRepo,), {
    "__doc__": "#2023: a plain command that stages a protected path is denied by the staged path check.",
    **_table_tests(PLAIN_GATED, ChainedRepo.assertGated)})
ChainedRefusals = type("ChainedRefusals", (ChainedRepo,), {
    "__doc__": "#2023: a command that may commit and is not plain is refused, with or without a trailer.",
    **_table_tests(REFUSED, ChainedRepo.assertRefused)})
ChainedAllowed = type("ChainedAllowed", (ChainedRepo,), {
    "__doc__": "#2023: plain commits of unprotected files, text that only names git commit, and other commands.",
    **_table_tests(ALLOWED, ChainedRepo.assertAllowed),
    **_table_tests(ALLOWED_U_STAGED, ChainedRepo.assertAllowed, stage_u=True)})


class ChainedGateEdges(ChainedRepo):
    """#2023: symlinks, an adopted project, injected errors, blocked_scripts and the mask's edges."""

    def test_protected_symlink(self):
        os.remove(os.path.join(self.repo, self.P))
        os.symlink("../../src/app.txt", os.path.join(self.repo, self.P))
        self.assertGated(f"git add {self.P} && git commit {self.M}")

    def test_adopted_template_managed_add(self):
        role = ".claude/agents/elon.md"
        self.write(".claude/settings.project.json", "{}\n")
        self.write(role, "old\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "adopt")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.write(role, "edited\n")
        self.assertDenied(f"git add {role} && git commit {self.M}", "template managed")

    def test_error_in_the_pass_refuses(self):
        reason = self.run_main_with(f"git add {self.U} && git commit {self.M}", "plain_commit_steps",
                                    RuntimeError("injected"))
        self.assertIn("the guard cannot read it with certainty", reason)

    def test_error_in_check_command_still_runs_the_pass(self):
        reason = self.run_main_with(f"git add {self.P} && git commit {self.M}", "check_command",
                                    RuntimeError("injected"))
        self.assertIn("Owner-approved:", reason)

    def test_blocked_scripts_mention_is_not_a_commit_gate_deny(self):
        os.makedirs(os.path.join(self.repo, ".claude", "hooks"), exist_ok=True)
        with open(os.path.join(self.repo, ".claude", "hooks", "guard-config.json"), "w") as f:
            json.dump({"blocked_scripts": ["deploy-raw.sh"]}, f)
        self.git("add", self.U)
        self.assertNotCommitDenied(f'git commit -m "mention deploy-raw.sh" && git add {self.P}')

    def test_F2_1_continuation_lone_commit(self):
        self.git("add", self.P)
        self.assertRefused(f"g\\\nit commit {self.M}")

    def test_refusal_message_in_full(self):
        reason = self.bash(f'git add {self.U} && git commit -m "tweak\n\nbody"')
        self.assertEqual(reason, (
            "This command commits, but the guard cannot read it with certainty (a newline; put each message "
            "paragraph in its own `-m`). Run `git add <paths>` and `git commit -m ...` as plain commands: literal "
            "program names, no variables or substitutions in the program or folder, no `eval`, `<shell> -c`, "
            "wrappers, subshells, functions, globs or line continuations. A heredoc message as "
            "`-m \"$(cat <<'EOF' ... EOF)\"` is fine."))

    def test_mask_keeps_commit_outside_the_value(self):
        for command in (f"echo \"gh issue comment --body '\" && git commit {self.M} && echo \"'\" &",
                        f"gh x --body 'y'$(git commit {self.M})",
                        f"eval --body \"$(cat <<'EOF'\n;git add {self.P}; git commit -m x\nEOF\n)\""):
            with self.subTest(command=command):
                self.assertRefused(command)



def _git(cwd, *args):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True)


class ProposedIntentDrafts(GuardTest):
    """#2658: a `Status: Proposed` intent draft commits and pushes without `Owner-approved:`, read from git objects
    only. Accepted or status-less intents, flips, symlinks and the guard logic itself still need the trailer."""
    TRAILER = "\n\nOwner-approved: mingster 2026-12-18"
    PROPOSED = "# Intent\n\nStatus: Proposed 2026-12-18\n\nBody.\n"
    ACCEPTED = "# Intent\n\nStatus: Accepted 2026-12-19\n\nBody.\n"

    def setUp(self):
        super().setUp()
        origin = os.path.join(self.home, "origin.git")
        self.repo = os.path.join(self.home, "repo")
        _git(self.home, "init", "-q", "--bare", "-b", "main", origin)
        _git(self.home, "clone", "-q", origin, self.repo)
        for k, v in (("user.email", "t@example.com"), ("user.name", "t"), ("commit.gpgsign", "false")):
            _git(self.repo, "config", k, v)
        self.write("web/app.ts", "v1\n")
        _git(self.repo, "add", "-A")
        _git(self.repo, "commit", "-q", "-m", "base")
        _git(self.repo, "push", "-q", "origin", "HEAD:main")
        _git(self.repo, "fetch", "-q", "origin")
        _git(self.repo, "checkout", "-q", "-b", "work")

    def write(self, rel, text):
        path = os.path.join(self.repo, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def stage(self, files):
        for rel, text in files.items():
            self.write(rel, text)
            _git(self.repo, "add", "--", rel)

    def commit_real(self, files, message):
        self.stage(files)
        _git(self.repo, "commit", "-q", "-m", message)

    def bash(self, command):
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.repo}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True, capture_output=True,
                             env=dict(os.environ, HOME=self.home), cwd=self.repo, timeout=30)
        self.assertEqual(out.returncode, 0, out.stderr)
        if not out.stdout.strip():
            return None
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"]

    def draft(self, status_text=None):
        return {"docs/intent/a/intent.md": status_text or self.PROPOSED,
                "docs/intent/a/spec.md": "# Spec\n", "docs/intent/a/tickets.md": "# Tickets\n"}

    # Allowed: the deadlock this fixes.
    def test_standalone_commit_of_proposed_draft_allowed(self):
        self.stage(self.draft())
        self.assertAllowed('git commit -m "docs(intent): draft a"')

    def test_heredoc_message_and_signoff_allowed(self):
        self.stage(self.draft())
        self.assertAllowed("git commit -s -m \"$(cat <<'EOF'\ndocs(intent): draft a\n\nRefs #1\nEOF\n)\"")

    def test_spec_beside_committed_proposed_intent_allowed(self):
        self.commit_real(self.draft(), "draft")
        self.stage({"docs/intent/a/spec.md": "# Spec v2\n"})
        self.assertAllowed('git commit -m "spec"')

    def test_push_and_pr_create_of_proposed_draft_allowed(self):
        self.commit_real(self.draft(), "draft")
        self.commit_real({"docs/intent/a/spec.md": "# Spec v2\n"}, "spec")
        self.assertAllowed("git push origin work")
        self.assertAllowed('gh pr create --title "x" --body "y"')

    # Refused: the status is not exactly Proposed.
    def test_accepted_intent_refused(self):
        self.stage(self.draft(self.ACCEPTED))
        self.assertDenied('git commit -m "accept"', "Owner-approved:")

    def test_status_history_with_accepted_refused(self):
        self.stage(self.draft("Status: Proposed 2026-12-18 · Accepted 2026-12-19\n"))
        self.assertDenied('git commit -m "accept"', "Owner-approved:")

    def test_missing_or_double_status_refused(self):
        for text in ("# Intent\n\nNo status.\n", "Status: Proposed\n\nStatus: Accepted 2026-12-19\n",
                     "**Status:** Proposed\n"):
            with self.subTest(text=text):
                self.stage(self.draft(text))
                self.assertDenied('git commit -m "x"', "Owner-approved:")

    def test_spec_beside_accepted_intent_refused(self):
        self.commit_real(self.draft(self.ACCEPTED), "accept" + self.TRAILER)
        self.stage({"docs/intent/a/spec.md": "# Spec v2\n"})
        self.assertDenied('git commit -m "spec"', "Owner-approved:")

    def test_flip_accepted_back_to_proposed_refused(self):
        self.commit_real(self.draft(self.ACCEPTED), "accept" + self.TRAILER)
        self.stage({"docs/intent/a/intent.md": self.PROPOSED})
        self.assertDenied('git commit -m "flip"', "Owner-approved:")

    def test_flip_against_origin_main_refused(self):
        self.commit_real(self.draft(self.ACCEPTED), "accept" + self.TRAILER)
        _git(self.repo, "push", "-q", "origin", "HEAD:main")
        _git(self.repo, "fetch", "-q", "origin")
        _git(self.repo, "checkout", "-q", "-b", "flip", "HEAD~1")
        self.stage(self.draft())
        self.assertDenied('git commit -m "flip"', "Owner-approved:")

    def test_symlinked_intent_refused(self):
        self.write("notes/proposed.md", self.PROPOSED)
        os.makedirs(os.path.join(self.repo, "docs/intent/a"))
        os.symlink("../../../notes/proposed.md", os.path.join(self.repo, "docs/intent/a/intent.md"))
        _git(self.repo, "add", "-A")
        self.assertDenied('git commit -m "link"', "Owner-approved:")

    def test_nested_path_refused(self):
        self.stage({**self.draft(), "docs/intent/a/sub/notes.md": "x\n"})
        self.assertDenied('git commit -m "nested"', "docs/intent/a/sub/notes.md")

    def test_index_is_read_not_the_worktree(self):
        self.stage(self.draft(self.ACCEPTED))
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.assertDenied('git commit -m "accept"', "Owner-approved:")

    # Refused: the commit may land something other than the index the guard read.
    def test_commit_that_is_not_standalone_refused(self):
        self.stage(self.draft())
        for command in ('git add docs/intent/a/intent.md && git commit -m "x"',
                        'git commit -am "x"', 'git commit -a -m "x"', 'git commit --amend -m "x"',
                        'git -C . commit -m "x"', 'git commit -m "x" > out.txt', 'git commit -m "x" -- docs',
                        'git commit -m "$HOME"', 'cd . && git commit -m "x"'):
            with self.subTest(command=command):
                self.assertDenied(command, "Owner-approved:")

    # Refused: the guard logic and protected-paths.sh never ride on a draft.
    def test_hook_and_protected_paths_beside_draft_refused(self):
        for rel in (".claude/hooks/x.py", "templates/agent-team/.claude/hooks/x.py", "script/lib/protected-paths.sh"):
            with self.subTest(rel=rel):
                self.stage({**self.draft(), rel: "v2\n"})
                reason = self.assertDenied('git commit -m "x"', "Owner-approved:")
                self.assertIn(rel, reason)
                self.assertNotIn("docs/intent/a/intent.md", reason)
                _git(self.repo, "rm", "-q", "--cached", "--", rel)

    def test_push_of_accepted_without_trailer_refused(self):
        self.commit_real(self.draft(), "draft")
        self.commit_real({"docs/intent/a/intent.md": self.ACCEPTED}, "accept")
        self.assertDenied("git push origin work", "Owner-approved:")
        self.assertDenied('gh pr create --title "x" --body "y"', "Owner-approved:")

    def test_push_of_flip_back_refused(self):
        self.commit_real(self.draft(self.ACCEPTED), "accept" + self.TRAILER)
        self.commit_real({"docs/intent/a/intent.md": self.PROPOSED}, "flip")
        self.assertDenied("git push origin work", "Owner-approved:")

    def test_push_of_hook_commit_refused(self):
        self.commit_real({**self.draft(), ".claude/hooks/x.py": "v2\n"}, "hook")
        reason = self.assertDenied("git push origin work", "Owner-approved:")
        self.assertIn(".claude/hooks/x.py", reason)

    # Review of #2665: paths are read from the repo root, whatever folder git runs from.
    def bash_in(self, command, folder):
        repo, self.repo = self.repo, os.path.join(self.repo, folder)
        try:
            return self.bash(command)
        finally:
            self.repo = repo

    def test_commit_and_push_from_subfolder_allowed(self):
        self.stage(self.draft())
        self.assertIsNone(self.bash_in('git commit -m "draft"', "web"))
        self.commit_real(self.draft(), "draft")
        self.assertIsNone(self.bash_in("git push origin work", "web"))
        self.assertIsNone(self.bash("git -C web push origin work"))

    def test_subfolder_decoy_does_not_exempt_accepted_intent(self):
        self.commit_real(self.draft(self.ACCEPTED), "accept" + self.TRAILER)
        _git(self.repo, "push", "-q", "origin", "HEAD:main")
        _git(self.repo, "fetch", "-q", "origin")
        self.stage({"docs/intent/a/intent.md": self.ACCEPTED + "edit\n",
                    "web/docs/intent/a/intent.md": self.PROPOSED})
        self.assertIsNotNone(self.bash_in('git commit -m "edit"', "web"))
        _git(self.repo, "commit", "-q", "-m", "edit")
        self.assertIsNotNone(self.bash_in("git push origin work", "web"))
        self.assertIsNotNone(self.bash("git -C web push origin work"))

    def test_carriage_return_inside_status_line_refused(self):
        for brk in ("\r", "\x0b", "\x0c", "\u2028"):
            with self.subTest(brk=repr(brk)):
                self.stage(self.draft(f"Status: Proposed 2026-12-18{brk}Accepted 2026-12-19\n"))
                self.assertDenied('git commit -m "accept"', "Owner-approved:")

    def test_crlf_proposed_intent_allowed(self):
        self.stage(self.draft("# Intent\r\n\r\nStatus: Proposed 2026-12-18\r\n"))
        self.assertAllowed('git commit -m "draft"')


class UnreadMailBeforePush(GuardTest):
    """#3417: a worker with unread coordinator mail reads it before `git push` or `gh pr create`."""
    PUSH = "git push origin HEAD:refs/heads/work"
    SHIPS = (PUSH, "git push -u origin HEAD", "git -C . push origin work", "gh pr create --title t --body b",
             "git add -A && git push origin work")
    UNREAD = "unread coordinator message"

    def setUp(self):
        super().setUp()
        self.bin = os.path.join(self.home, "bin")
        os.makedirs(self.bin)
        self.calls = os.path.join(self.home, "orca-calls")
        self.transcript = os.path.join(self.home, "transcript.jsonl")
        self.brief("Finish with `orca orchestration send --from term_w --type worker_done --dispatch-id ctx_w`.")
        self.worker()

    def brief(self, text):
        with open(self.transcript, "w") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")

    def worker(self, handle="term_w", dispatch="ctx_w", path=None):
        self.extra_env = {"PATH": path or self.bin + os.pathsep + os.environ["PATH"],
                          "ORCA_TERMINAL_HANDLE": handle, "ORCA_DISPATCH_ID": dispatch}

    def fake_orca(self, body):
        path = os.path.join(self.bin, "orca")
        with open(path, "w") as f:
            f.write(f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{self.calls}"\n{body}\n')
        os.chmod(path, 0o755)

    def inbox(self, *messages):
        self.fake_orca("cat <<'JSON'\n" + json.dumps({"ok": True, "result": {"messages": list(messages)}}) + "\nJSON")

    def test_unread_mail_blocks_push_and_pr_create(self):
        self.inbox({"id": "msg_1", "from": "run:r1", "type": "status", "subject": "stop: design replaced"})
        for command in self.SHIPS:
            with self.subTest(command=command):
                reason = self.assertDenied(command, self.UNREAD)
                self.assertIn("orca orchestration check", reason)

    def test_empty_inbox_allows_push_and_pr_create(self):
        self.inbox()
        for command in self.SHIPS:
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_peek_is_read_only_and_names_this_worker(self):
        self.inbox()
        self.assertAllowed(self.PUSH)
        with open(self.calls) as f:
            self.assertEqual(f.read().splitlines(), ["orchestration check --peek --json --terminal term_w"])
        os.remove(self.calls)
        self.worker(handle="")
        self.assertAllowed(self.PUSH)
        with open(self.calls) as f:
            self.assertEqual(f.read().splitlines(), ["orchestration check --peek --json --dispatch ctx_w"])

    def test_fails_open_when_the_inbox_cannot_be_read(self):
        for name, body in (("exit 1", "echo '{\"ok\":false}'; exit 1"), ("not json", "echo oops"),
                           ("no messages key", "echo '{\"ok\":true,\"result\":{}}'"),
                           ("failed with messages", "echo '{\"result\":{\"messages\":[{\"id\":\"m\"}]}}'; exit 3"),
                           ("slower than the bound", "exec sleep 30")):
            with self.subTest(orca=name):
                self.fake_orca(body)
                started = time.monotonic()
                self.assertAllowed(self.PUSH)
                self.assertLess(time.monotonic() - started, 10)

    def test_fails_open_without_orca_on_path(self):
        self.inbox({"id": "msg_1"})
        clean = os.pathsep.join(d for d in os.environ["PATH"].split(os.pathsep)
                                if d and not os.path.exists(os.path.join(d, "orca")))
        self.worker(path=clean)
        self.assertAllowed(self.PUSH)
        self.assertAllowed("gh pr create --title t --body b")

    def test_only_the_session_the_brief_was_sent_to_is_asked(self):
        # The suite itself may run inside an Orca terminal: an inherited identity must never reach the live inbox.
        self.inbox({"id": "msg_1"})
        for name, setup in (("no Orca identity", lambda: self.worker(handle="", dispatch="")),
                            ("brief names another terminal", lambda: self.worker(handle="term_x", dispatch="ctx_x")),
                            ("brief names no terminal", lambda: self.brief("Worker role: fullstack-dev\n\n# task\n")),
                            ("no brief", lambda: setattr(self, "transcript", None))):
            with self.subTest(session=name):
                setup()
                self.assertAllowed(self.PUSH)
                self.assertFalse(os.path.exists(self.calls))

    def test_other_commands_do_not_peek(self):
        self.inbox({"id": "msg_1"})
        for command in ("git status", "git commit -m x", "git fetch origin", "gh pr view 1", "gh pr edit 1 --title t",
                        "echo git push", "orca orchestration check"):
            with self.subTest(command=command):
                self.assertAllowed(command)
        self.assertFalse(os.path.exists(self.calls))


if __name__ == "__main__":
    unittest.main()
