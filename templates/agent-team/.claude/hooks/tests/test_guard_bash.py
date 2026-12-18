"""Tests for .claude/hooks/guard-bash.py, the secrets dir rule (#4926).

Run from the repo root: python3 -m unittest discover -s .claude/hooks/tests
The hook runs as Claude Code does (JSON on stdin) with HOME pointed at a temporary folder.
"""
import importlib.util
import datetime
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

# sync copies this file into a project that keeps guard-bash.py, and does not copy tmpdir_leak.py.
try:
    from tmpdir_leak import setUpModule, tearDownModule
except ImportError:
    def setUpModule():
        pass

    def tearDownModule():
        pass

HOOK = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "guard-bash.py")


def _python3_name(name):
    if name == "python3":
        return True
    if not name.startswith("python3."):
        return False
    rest = name[len("python3."):]
    return bool(rest) and rest.isdigit()


def _python3_version(path):
    try:
        out = subprocess.run(
            [path, "-c", "import sys; print('%d.%d.%d' % sys.version_info[:3])"],
            capture_output=True, text=True, timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if out.returncode != 0 or not out.stdout.strip():
        return None
    parts = out.stdout.strip().splitlines()[-1].strip().split(".")
    if len(parts) != 3:
        return None
    try:
        return tuple(int(part) for part in parts)
    except ValueError:
        return None


def oldest_python3():
    """The oldest python3 binary on PATH and the usual system prefixes."""
    seen = set()
    found = []
    directories = ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin", "/bin"]
    directories.extend(os.environ.get("PATH", "").split(os.pathsep))
    for directory in directories:
        if not directory or not os.path.isdir(directory):
            continue
        try:
            names = os.listdir(directory)
        except OSError:
            continue
        for name in names:
            if not _python3_name(name):
                continue
            path = os.path.join(directory, name)
            if not os.path.isfile(path) or not os.access(path, os.X_OK):
                continue
            try:
                key = os.path.realpath(path)
            except OSError:
                continue
            if key in seen:
                continue
            seen.add(key)
            version = _python3_version(path)
            if version:
                found.append((version, path))
    if not found:
        return None
    found.sort()
    return found[0][1]


class GuardTest(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="guard-home-")
        self.addCleanup(shutil.rmtree, self.home, ignore_errors=True)
        # #960: a host with /usr/local/etc/agent-team would make the guard ignore the temp home approval.
        # addCleanup, not enterContext: that needs Python 3.11 and the system python on some fleet hosts is 3.9 (#1129).
        patcher = mock.patch.dict(os.environ, {"GUARD_APPROVAL_ROOT": os.path.join(self.home, "no-root")})
        patcher.start()
        self.addCleanup(patcher.stop)

    def bash(self, command):
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.home}
        transcript = getattr(self, "transcript", None)
        if transcript:
            payload["transcript_path"] = transcript
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True,
                             capture_output=True, env=dict(os.environ, HOME=self.home, **getattr(self, "extra_env", {})),
                             cwd=self.home, timeout=20)
        self.assertEqual(out.returncode, 0, out.stderr)
        if not out.stdout.strip():
            return None
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"]

    def assertDenied(self, command, needle=None):
        reason = self.bash(command)
        self.assertIsNotNone(reason, f"expected deny: {command}")
        if needle:
            self.assertIn(needle, reason)
        return reason

    def assertAllowed(self, command):
        self.assertIsNone(self.bash(command), f"expected allow: {command}")


class SecretsDirReads(GuardTest):
    """Every Bash read of the secrets dir is denied (#4926); fake paths only, nothing is read."""
    S = "~/work/secrets/service/fake-token"

    def test_readers_denied(self):
        for tool in ("cat", "less", "more", "awk '{print}'", "sed -n p", "grep -q x", "grep x", "rg x", "head -1",
                     "tail -1", "cut -c1-5", "strings", "xxd", "od -c", "base64", "tac", "nl", "sort", "jq .",
                     "wc -c", "cmp /dev/null", "source", "xargs -a"):
            with self.subTest(tool=tool):
                self.assertDenied(f"{tool} {self.S}", "secrets")

    def test_redirects_and_substitutions_denied(self):
        for command in (f"cat < {self.S}", f"x=$(<{self.S})", f"x=$(< {self.S})", f"echo `cat {self.S}`",
                        f"read -r x < {self.S}", f"printf %s \"$(cat {self.S})\" | pbcopy"):
            with self.subTest(command=command):
                self.assertDenied(command, "secrets")

    def test_copies_out_denied(self):
        for command in (f"cp {self.S} /tmp/x", f"mv {self.S} /tmp/x", f"ln -s {self.S} /tmp/x",
                        f"rsync -a {self.S} /tmp/x", f"scp {self.S} host:/tmp/x", f"cp -t /tmp {self.S}",
                        f"install {self.S} /tmp/x"):
            with self.subTest(command=command):
                self.assertDenied(command, "secrets")

    def test_interpreters_and_browser_denied(self):
        for command in (f"python3 -c \"print(open('{self.S}').read())\"", f"python3 {self.S}",
                        f"node -e \"console.log(require('fs').readFileSync('{self.S}','utf8'))\"",
                        f"bun -e \"console.log(await Bun.file('{self.S}').text())\"",
                        f"bash -c 'cat {self.S}'", f"sh {self.S}", f"perl -ne print {self.S}",
                        f"agent-browser vault import {self.S}", f"agent-browser auth save x < {self.S}",
                        f"agent-browser upload '#f' {self.S}"):
            with self.subTest(command=command):
                self.assertDenied(command, "secrets")

    def test_cd_into_secrets_denied(self):
        self.assertDenied("cd ~/work/secrets/service && cat fake-token")
        self.assertDenied("cd secrets; ls")

    def test_non_reading_commands_allowed(self):
        for command in (f"ls -la {self.S}", f"stat {self.S}", f"test -s {self.S}", f"chmod 600 {self.S}",
                        "mkdir -p ~/work/secrets/x", f"cp /tmp/x {self.S}", f"printf x > {self.S}",
                        f"echo hi >> {self.S}", f"touch {self.S}", "cat docs/secrets-policy.md"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_expansion_that_hides_the_credential_dir_is_denied(self):
        for command in ("ls ~/work/secrets*", "cat ~/work/secrets/svc/t*", "cat ~/work/secret?/token",
                        "find ~/work/secrets -exec cat {} ;", "find ~/work/secrets | xargs cat"):
            with self.subTest(command=command):
                reason = self.assertDenied(command)
                self.assertTrue("secret" in reason.lower() or "credential" in reason.lower(), reason)

    def test_stdin_redirect_denied_with_no_configured_exemption(self):
        for cmd in ("cat", "tee /tmp/x", "bash", "python3", "ssh host 'cat'"):
            with self.subTest(cmd=cmd):
                self.assertDenied(f"{cmd} < {self.S}", "secrets")


class PatternKills(GuardTest):
    def test_pattern_kills_denied(self):
        for cmd in [
            'pkill -f "next dev"',
            'pkill -f "next dev" -n; pkill -f "next-server"',
            "pkill -f ship.sh; pkill -f worker-finish",
            "pkill -x node",
            "killall node",
            "/usr/bin/pkill next",
            "kill $(pgrep -f next-server)",
            "kill -9 `pgrep node`",
            "pgrep -f next | xargs kill",
            "sudo pkill -f next",
            "command pkill -f next",
            "env pkill -f next",
            "echo $(pkill -f next)",
            'bash -c "pkill -f next"',
            "if true; then pkill foo; fi",
        ]:
            self.assertDenied(cmd, "lsof -ti tcp:<port> -sTCP:LISTEN")

    def test_port_owner_and_pidfile_allowed(self):
        for cmd in [
            "kill $(lsof -ti tcp:3016 -sTCP:LISTEN)",
            "kill $(cat /tmp/dev-3016.pid)",
            "kill 12345",
            "kill %1",
            "kill $!",
            "echo 'never pkill -f'",
            'echo "never pkill"',
            "grep -rn pkill .claude",
        ]:
            self.assertAllowed(cmd)


class LiteralDataHeavyGuard(GuardTest):
    """Literal heavy-looking text in data must not trip the gate (#443)."""

    HEAVY = "heavy-gate"

    def test_single_quoted_python_write_text_plain(self):
        self.assertAllowed(
            "python3 -c 'from pathlib import Path; Path(\"x\").write_text(\"bun test x\")'"
        )

    def test_single_quoted_python_write_text_literal_backticks(self):
        self.assertAllowed(
            "python3 -c 'from pathlib import Path; Path(\"x\").write_text(\"`bun test x`\")'"
        )

    def test_single_quoted_python_write_text_literal_dollar_expansion(self):
        self.assertAllowed(
            "python3 -c 'from pathlib import Path; Path(\"x\").write_text(\"$(bun test x)\")'"
        )

    def test_standalone_quoted_cat_report_heredoc(self):
        self.assertAllowed(
            "cat > /tmp/report.md <<'EOF'\n"
            "bun test x\n"
            "`bun test y`\n"
            "$(bun test z)\n"
            "EOF"
        )

    def test_standalone_double_quoted_heredoc_delimiter(self):
        self.assertAllowed(
            "cat > /tmp/report.md <<\"EOF\"\n"
            "bun test x\n"
            "EOF"
        )

    def test_tab_stripped_heredoc_delimiter(self):
        self.assertAllowed(
            "cat > /tmp/report.md <<-'EOF'\n"
            "\tbun test x\n"
            "\tEOF"
        )

    def test_escaped_dollar_in_double_quotes_is_data(self):
        self.assertAllowed(r'echo "\$(bun test x)"')

    def test_grep_with_literal_bun_test_allowed(self):
        self.assertAllowed("grep 'bun test x' README.md")

    def test_active_double_quoted_substitution_denied(self):
        self.assertDenied('echo "$(bunx playwright test)"', self.HEAVY)

    def test_active_backticks_denied(self):
        self.assertDenied("echo `bunx playwright test`", self.HEAVY)

    def test_mixed_quoted_and_active_substitution_denied(self):
        self.assertDenied(r'echo "a"$(bunx playwright test)"b"', self.HEAVY)

    def test_multiple_active_substitutions_denied(self):
        self.assertDenied("echo $(bunx playwright test) $(bun run build)", self.HEAVY)

    def test_nested_active_substitutions_denied(self):
        self.assertDenied("echo $(echo $(bunx playwright test))", self.HEAVY)

    def test_nested_backticks_inside_active_substitution_denied(self):
        self.assertDenied("echo $(echo `bunx playwright test`)", self.HEAVY)

    def test_command_after_report_terminator_denied(self):
        self.assertDenied(
            "cat > /tmp/r.md <<'EOF'\n"
            "literal line\n"
            "EOF\n"
            "bunx playwright test",
            self.HEAVY,
        )

    def test_missing_terminator_conservative_denied(self):
        self.assertDenied(
            "cat > /tmp/r.md <<'EOF'\n"
            "line\n"
            "bunx playwright test",
            self.HEAVY,
        )

    def test_piped_cat_to_bash_conservative_denied(self):
        self.assertDenied(
            "cat <<'EOF' | bash\n"
            "bunx playwright test\n"
            "EOF",
            self.HEAVY,
        )

    def test_unquoted_heredoc_expansion_conservative_denied(self):
        self.assertDenied(
            "cat > /tmp/r.md <<EOF\n"
            "bunx playwright test\n"
            "EOF",
            self.HEAVY,
        )

    def test_bash_c_with_quoted_heredoc_literal_allowed(self):
        self.assertAllowed("bash -c \"cat <<'EOF'\\nbun test x\\nEOF\"")


class ShellScriptBoundary(GuardTest):
    """Command strings are JSON data only; the hook never executes them."""

    def test_outer_double_quoted_multiline_report_does_not_hide_expansion(self):
        self.assertDenied("bash -c \"\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n\"", "heavy-gate")

    def test_outer_double_quoted_report_backticks_denied(self):
        self.assertDenied("bash -c \"\ncat > /tmp/r.md <<'EOF'\n`bunx playwright test`\nEOF\n\"", "heavy-gate")

    def test_report_header_inside_substitution_does_not_hide_heavy_job(self):
        self.assertDenied("echo $(\ncat > /tmp/r.md <<'EOF'\nbunx playwright test\nEOF\n)", "heavy-gate")

    def test_report_header_after_line_continuation_is_not_standalone(self):
        self.assertDenied("echo \\\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF", "heavy-gate")

    def test_leading_blank_lines_keep_standalone_report_literal(self):
        self.assertAllowed("\n  \ncat > /tmp/r.md <<'EOF'\n$(bun test x)\nEOF")

    def test_consecutive_leading_reports_keep_literal_bodies(self):
        self.assertAllowed("cat > /tmp/a.md <<'ONE'\n$(bun test x)\nONE\ncat > /tmp/b.md <<'TWO'\n`bun test x`\nTWO")

    def test_report_after_plain_command_keeps_literal_body(self):
        self.assertAllowed("echo ready\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF")

    def test_unclosed_text_sink_heredoc_after_another_command_is_checked(self):
        self.assertDenied("mkdir -p /tmp/out\ncat > /tmp/out/r.md <<'EOF'\n$(bunx playwright test)", "heavy-gate")

    def test_apostrophe_in_earlier_comment_or_heredoc_body_keeps_brief_literal(self):
        self.assertAllowed("# owner's note\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF")
        self.assertAllowed("python3 - <<'PY'\n# it's (\nprint(1)\nPY\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF")

    def test_comment_paren_or_case_label_in_substitution_does_not_close_it(self):
        self.assertDenied("echo $(\n# )\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n)", "heavy-gate")
        self.assertDenied("echo $(case x in a) ;; esac\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n)",
                          "heavy-gate")

    def test_quoted_paren_inside_substitution_does_not_close_it(self):
        self.assertDenied("echo \"$(echo \"${x:-\")\" #}\")\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n\"",
                          "heavy-gate")
        self.assertDenied("echo $(echo $'\\')' # '\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n)",
                          "heavy-gate")

    def test_non_ascii_text_on_a_shell_line(self):
        self.assertDenied("echo 測試 && bunx playwright test", "heavy-gate")
        self.assertAllowed("echo 測試\ncat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF")

    def test_exception_in_the_strip_path_returns_the_unstripped_command(self):
        spec = importlib.util.spec_from_file_location("guard_bash_strip_inject", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        command = "cat > /tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF"
        for name in ("_strip_report_heredocs", "text_sink_heredoc"):
            with self.subTest(patched=name), mock.patch.object(mod, name, side_effect=RuntimeError("boom")):
                self.assertEqual(mod.report_command_text(command), command)
        with mock.patch.object(mod, "text_sink_heredoc", side_effect=RuntimeError("boom")):
            payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}, "cwd": os.getcwd()})
            buf = io.StringIO()
            with mock.patch("sys.stdin", io.StringIO(payload)), mock.patch("sys.stdout", buf):
                with self.assertRaises(SystemExit):
                    mod.main()
            self.assertEqual(json.loads(buf.getvalue())["hookSpecificOutput"]["permissionDecision"], "deny")

    def test_single_quoted_shell_script_active_dollar_denied(self):
        self.assertDenied("bash -c 'echo \"$(bunx playwright test)\"'", "heavy-gate")

    def test_backticks_in_script_denied(self):
        self.assertDenied("sh -c 'echo `bunx playwright test`'", "heavy-gate")

    def test_nested_shell_script_denied(self):
        self.assertDenied('bash -c \'sh -c \'"\'"\'echo "$(bunx playwright test)"\'"\'"\'\'', "heavy-gate")

    def test_literal_dollar_script_data_allowed(self):
        self.assertAllowed('bash -c \'printf \'"\'"\'%s\'"\'"\' \'"\'"\'$(bun test x)\'"\'"\'\'')

    def test_literal_backtick_script_data_allowed(self):
        self.assertAllowed('bash -c \'printf \'"\'"\'%s\'"\'"\' \'"\'"\'`bun test x`\'"\'"\'\'')

    def test_escaped_dollar_script_data_allowed(self):
        self.assertAllowed('bash -c \'echo "\\$(bun test x)"\'')

    def test_literal_and_active_script_fragments_denied(self):
        self.assertDenied(
            'bash -c \'printf \'"\'"\'%s\'"\'"\' \'"\'"\'$(bun test x)\'"\'"\'; echo $(bunx playwright test)\'',
            "heavy-gate")

    def test_real_newline_shell_fed_heredoc_conservative_denied(self):
        self.assertDenied(
            'bash -c \'cat > /tmp/r.md <<\'"\'"\'EOF\'"\'"\'\nbunx playwright test\nEOF\'',
            "heavy-gate")

    def test_deeply_nested_shell_script_cannot_skip_guard(self):
        self.assertDenied('sh -c \'sh -c \'"\'"\'sh -c \'"\'"\'"\'"\'"\'"\'"\'"\'sh -c \'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'sh -c \'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'echo "$(bunx playwright test)"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'\'"\'"\'"\'"\'"\'"\'"\'"\'\'"\'"\'\'')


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
        for command in ("gh pr merge 12 --merge", "gh pr view 12 --json state", "gh pr merge 12 --auto --merge"):
            with self.subTest(command=command):
                self.assertAllowed(command)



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


class BlockedScriptMentions(GuardTest):
    """A blocked script name outside the plain line grammar denies, fail closed (#1381, #1383)."""

    def setUp(self):
        super().setUp()
        cfg = os.path.join(self.home, "guard-config.json")
        with open(cfg, "w") as f:
            json.dump({"blocked_scripts": ["deploy-raw.sh"]}, f)
        self.extra_env = {"GUARD_CONFIG": cfg}

    def _module(self):
        spec = importlib.util.spec_from_file_location("guard_bash_mentions", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_plain_shell_line_grammar(self):
        plain = self._module()._plain_shell_line
        for line in ("cat bin/deploy-raw.sh", "git commit -m 'fix deploy-raw.sh'", "echo \"a # b\" # it's",
                     "cat > a.md <<'EOF'", "git commit -F - <<-\"EOF\"  # note", "ls; echo '<<x'", "# a \" in a comment"):
            with self.subTest(line=line):
                self.assertIsNotNone(plain(line))
        for line in ("echo \"", "echo a#\"", "echo $x", "echo `x`", "bash \\", "cat <(x)", "echo >(x)",
                     "cat <<EOF", "cat <<'A' <<'B'", "cat <<'EOF-1'", "cat <<E'O'F", "cat <<'1'", "cat <<\\",
                     "cat <<'EOF' > f", "bash <<< x", "x\r"):
            with self.subTest(line=line):
                self.assertIsNone(plain(line))

    def test_plain_mentions_allowed(self):
        for command in ("cat bin/deploy-raw.sh", "grep -n set bin/deploy-raw.sh | head",
                        "git add bin/deploy-raw.sh && git commit -m 'fix: deploy-raw.sh exit code'",
                        "ls bin # deploy-raw.sh lives here",
                        "git commit -F - <<'EOF'\nbash bin/deploy-raw.sh $(x) was refused\nEOF",
                        "mkdir -p /tmp/o\ncat > /tmp/o/a.md <<'EOF'\n`bash bin/deploy-raw.sh`\nEOF\nls /tmp/o"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_unplain_mentions_denied(self):
        for command in ("cat bin/deploy-raw.sh\necho \"\nx\"", "echo $HOME bin/deploy-raw.sh",
                        "python3 - <<'PY'\nprint(open('bin/deploy-raw.sh').read())\nPY",
                        "cat <<'EOF'\nbin/deploy-raw.sh\n", "echo \"$(echo \")\"; bash bin/deploy-ra\"w\".sh)\"",
                        "ls\nbash bin/deploy-raw.sh"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_an_error_in_the_mention_check_denies(self):
        mod = self._module()
        mod.BLOCKED_SCRIPTS = {"deploy-raw.sh"}
        with mock.patch.object(mod, "_plain_shell_line", side_effect=RuntimeError("boom")), \
                mock.patch.object(mod, "deny", side_effect=SystemExit(0)) as deny:
            with self.assertRaises(SystemExit):
                mod.check_blocked_script_mentions("cat bin/deploy-raw.sh")
        deny.assert_called_once()

    def test_perl_glued_code_flag_is_scanned(self):
        for flag in ("-e", "-le", "-ne", "-E"):
            command = f"perl {flag}system+q:ba:.q:sh:,q:x.sh:"
            with self.subTest(command=command):
                self.assertDenied(command, "starts a process")
        self.assertAllowed("perl -lne print file.txt")


class ProjectConfigRules(GuardTest):
    """Rules a project turns on in guard-config.json, driven by a sample config."""
    SHA = "0123456789abcdef0123456789abcdef01234567"
    CONFIG = {
        "approval_namespace": "sample",
        "secrets_dir": "vault/secrets",
        "sign_in_script": "bin/sign-in.sh",
        "secrets_dir_exceptions": [
            "the sign in, run `bin/sign-in.sh <url> <email>`, which types the password without printing it;",
            "and the admin door, run `bin/admin-door.sh <action>`, which sends the key without printing it.",
        ],
        "force_push_branches": ["*"],
    }

    def setUp(self):
        super().setUp()
        self.approval_dir = os.path.join(self.home, ".config", "sample")
        os.makedirs(self.approval_dir)
        self.approval = os.path.join(self.approval_dir, "approval.json")
        self.use_config(self.CONFIG)

    def use_config(self, cfg):
        path = os.path.join(self.home, "guard-config.json")
        with open(path, "w") as f:
            json.dump(cfg, f)
        self.extra_env = {"GUARD_CONFIG": path}

    def approve(self, **record):
        now = int(time.time())
        with open(self.approval, "w") as f:
            json.dump({"created_at": now, "expires_at": now + 1800, **record}, f)

    def edit(self, path):
        payload = {"tool_name": "Write", "tool_input": {"file_path": path, "content": "x"}, "cwd": self.home}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True, capture_output=True,
                             env=dict(os.environ, HOME=self.home, **self.extra_env), cwd=self.home, timeout=20)
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"] if out.stdout.strip() else None

    def test_force_push_branches_star_guards_every_branch(self):
        for command in ("git push --force origin feature", "git push -f origin x", "git push origin +x",
                        "sh -c \"cd web && git push -f origin x\""):
            with self.subTest(command=command):
                self.assertDenied(command, "force-push")

    def test_force_push_approval_covers_its_branch_only(self):
        self.approve(scope="force-push", target="feature")
        self.assertAllowed("git push --force origin feature")
        self.assertDenied("git push --force origin other", "force-push other")

    def test_force_push_default_guards_main_only(self):
        self.use_config({})
        self.assertAllowed("git push --force origin feature")
        self.assertDenied("git push --force origin main", "force-push main")

    def test_force_push_config_never_drops_main(self):
        for cfg in ([], ["release/*"]):
            with self.subTest(force_push_branches=cfg):
                self.use_config({"force_push_branches": cfg})
                self.assertDenied("git push --force origin main", "force-push main")
                self.assertDenied("git push -f origin HEAD:main", "force-push main")

    def test_secrets_deny_names_every_configured_exception(self):
        for command in ("cat vault/secrets/admin/key", "head -c 20 vault/secrets/admin/key",
                        "x=$(<vault/secrets/admin/key)", "cp vault/secrets/admin/key /tmp/k"):
            with self.subTest(command=command):
                reason = self.assertDenied(command, "bin/admin-door.sh <action>")
                self.assertIn("bin/sign-in.sh <url> <email>", reason)
        self.assertAllowed("bin/admin-door.sh status")

    def test_nan_expiry_is_no_approval(self):
        self.approve(scope="promote", target=self.SHA, schema=True, apply=True, expires_at=float("nan"))
        self.assertDenied(f"bin/apply-production-sql.sh {self.SHA} x.sql", "--schema --apply")

    def go_live(self, until):
        cfg = dict(self.CONFIG)
        if until:
            cfg["pre_go_live_secrets"] = {"script": "set-production-secret.sh", "until": until}
        self.use_config(cfg)

    def test_pre_go_live_secret_needs_no_approval_before_the_date(self):
        self.go_live("2999-12-31")
        self.assertAllowed(f"bin/set-production-secret.sh {self.SHA} --host prod-1 STORE_DOCUMENTS_KEY")
        self.assertAllowed(f"bin/set-production-secret.sh {self.SHA} --host prod-1 LINE_EGRESS_IP")
        self.assertAllowed(f"bin/set-production-secret.sh {self.SHA} --host prod-1 --copy-to-standby STORE_DOCUMENTS_KEY")
        self.assertAllowed(f"bin/set-production-secret.sh {self.SHA} --copy-to-standby OTHER_KEY")

    def test_pre_go_live_window_is_only_store_documents_on_prod_1(self):
        self.go_live("2999-12-31")
        self.assertDenied(f"bin/set-production-secret.sh {self.SHA} STORE_DOCUMENTS_KEY", "--schema --apply")
        self.assertDenied(f"bin/set-production-secret.sh {self.SHA} --host prod-1 OTHER_KEY", "--schema --apply")
        self.assertDenied(f"bin/set-production-secret.sh {self.SHA} --host prod-2 STORE_DOCUMENTS_KEY", "--schema --apply")
        self.assertDenied(f"bin/set-production-secret.sh {self.SHA} --host prod-1 STORE_DOCUMENTS_KEY OTHER_KEY",
                          "--schema --apply")

    def test_pre_go_live_secret_denied_on_and_after_the_date(self):
        today = time.strftime("%Y-%m-%d", time.gmtime())
        for until in (today, "2000-01-01"):
            with self.subTest(until=until):
                self.go_live(until)
                self.assertDenied(f"bin/set-production-secret.sh {self.SHA} --host prod-1 STORE_DOCUMENTS_KEY", "--schema --apply")

    def test_pre_go_live_secret_denied_without_the_key_or_with_a_bad_date(self):
        for until in (None, "soon", "2999-1-1"):
            with self.subTest(until=until):
                self.go_live(until)
                self.assertDenied(f"bin/set-production-secret.sh {self.SHA} --host prod-1 STORE_DOCUMENTS_KEY", "--schema --apply")

    def host_go_live(self, until):
        cfg = dict(self.CONFIG, production_hosts=["prod.example"])
        if until:
            cfg["pre_go_live_host"] = {"until": until}
        self.use_config(cfg)

    def test_pre_go_live_host_command_needs_no_approval_before_the_date(self):
        self.host_go_live("2999-12-31")
        self.assertAllowed("ssh root@prod.example reboot")
        self.assertAllowed("scp x.txt root@prod.example:/tmp/")

    def test_pre_go_live_host_command_denied_on_and_after_the_date(self):
        today = datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).strftime("%Y-%m-%d")
        for until in (today, "2000-01-01", None, "soon", "2999-1-1"):
            with self.subTest(until=until):
                self.host_go_live(until)
                self.assertDenied("ssh root@prod.example reboot", "owner-approve.sh")

    def test_pre_go_live_host_waiver_exempts_no_other_gate(self):
        self.host_go_live("2999-12-31")
        self.assertDenied(f"bin/apply-production-sql.sh {self.SHA} x.sql", "--schema --apply")
        self.assertDenied(f"bin/set-production-secret.sh {self.SHA} --host prod-1 OTHER_KEY", "--schema --apply")

    def promote_go_live(self, until):
        cfg = dict(self.CONFIG, production_branches=["production"], promote_scripts=["promote-production.sh"],
                   rollback_scripts=["rollback-production.sh"])
        if until:
            cfg["pre_go_live_host"] = {"until": until}
        self.use_config(cfg)

    def test_pre_go_live_promote_and_schema_need_no_approval_before_the_date(self):
        self.promote_go_live("2999-12-31")
        self.assertAllowed(f"bin/promote-production.sh {self.SHA}")
        self.assertAllowed(f"SCHEMA_APPROVED=1 bin/promote-production.sh {self.SHA}")

    def test_pre_go_live_promote_and_schema_denied_on_and_after_the_date(self):
        today = datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).strftime("%Y-%m-%d")
        for until in (today, "2000-01-01", None, "soon"):
            with self.subTest(until=until):
                self.promote_go_live(until)
                self.assertDenied(f"bin/promote-production.sh {self.SHA}", "owner-approve.sh")
                self.assertDenied(f"SCHEMA_APPROVED=1 bin/promote-production.sh {self.SHA}", "--schema")

    def test_pre_go_live_promote_waiver_exempts_no_other_gate(self):
        self.promote_go_live("2999-12-31")
        self.assertDenied(f"git push origin {self.SHA}:production", "owner-approve.sh")
        self.assertDenied("git push origin --delete production", "never an agent")
        self.assertDenied(f"bin/apply-production-sql.sh {self.SHA} x.sql", "--schema --apply")

    def test_pre_go_live_rollback_needs_no_approval_before_the_date(self):
        self.promote_go_live("2999-12-31")
        self.assertAllowed(f"bin/rollback-production.sh {self.SHA}")

    def test_pre_go_live_rollback_denied_on_and_after_the_date(self):
        today = datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).strftime("%Y-%m-%d")
        for until in (today, "2000-01-01", None, "soon"):
            with self.subTest(until=until):
                self.promote_go_live(until)
                self.assertDenied(f"bin/rollback-production.sh {self.SHA}", "rollback")

    def test_pre_go_live_date_exempts_no_other_apply_script(self):
        self.go_live("2999-12-31")
        self.assertDenied(f"bin/apply-production-sql.sh {self.SHA} x.sql", "--schema --apply")
        self.assertDenied(f"bin/run-production-data-step.sh {self.SHA} some-step", "--schema --apply")

    def test_commit_message_heredoc_is_data(self):
        # #2023: `shellcheck`, not `bash -n`, since `bash` in a command that commits is refused.
        self.assertAllowed("shellcheck x.sh && git commit -F - <<'EOF'\nadd bin/owner-approve.sh\nEOF")
        self.assertAllowed("git commit -q -F- <<\"EOF\"\ngit push -f origin main\nEOF")
        self.assertDenied("git commit -F - <<EOF\nbin/owner-approve.sh host\nEOF")  # unquoted: expands
        self.assertDenied("git commit -F - <<'EOF'\nmsg\nEOF\ngit push -f origin x", "force-push")

    def test_message_naming_the_approval_file_goes_by_body_file(self):
        """#928: message text lives in a file written with the Write tool, so the command line never names it."""
        msg = os.path.join(self.home, "msg.md")
        for command in (f"gh issue comment 5 --body-file {msg}", f"gh pr comment 5 --body-file {msg}",
                        f"gh pr create --title t --body-file {msg}", f"gh issue comment 5 --body-file - < {msg}",
                        f"cat {msg} | gh issue comment 5 --body-file -"):
            with self.subTest(command=command):
                self.assertAllowed(command)
        self.assertAllowed(f'orca orchestration send --subject s --body "see {self.approval} and bin/owner-approve.sh"')

    def test_body_file_cannot_read_or_write_the_approval_file(self):
        for command in (f"gh issue comment 5 --body-file {self.approval}",
                        f"gh release download v1 -O {self.approval}",
                        f"echo x > {self.approval}", f"rm {self.approval}", f"cp x {self.approval}",
                        f"mv x {self.approval}", f"chmod 777 {self.approval}", "bin/owner-approve.sh host"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_nested_command_next_to_the_owner_files_is_denied(self):
        a, s = self.approval, "bin/owner-approve.sh host"
        for command in (f"{s} | gh issue comment 5 --body-file -", f"gh issue comment 5 --body-file <(cat {a})",
                        f"tee >(rm {a})", f"cat $(echo {a})", f"echo $(rm {a})"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_nested_commands_without_the_owner_files_still_pass(self):
        for command in ("diff <(echo a) <(echo b)", "cat <(date)", "echo $(date) > /dev/null"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_single_quoted_or_escaped_nested_syntax_is_plain_text(self):
        self.assertAllowed("gh issue comment 5 --body 'see <(x) and bin/owner-approve.sh'")
        self.assertAllowed('gh issue comment 5 --body "see \\$(x) and bin/owner-approve.sh"')
        self.assertAllowed(f'gh issue comment 5 --body "<(x) {self.approval}"')  # `<(` is text inside double quotes

    def test_file_flag_spellings_are_a_read_of_that_path(self):
        a = self.approval
        folder_file = os.path.join(self.approval_dir, "approval-secret")
        secret = "vault/secrets/key"
        for path in (a, folder_file, secret, os.path.join(self.approval_dir, "other")):
            for command in (f"gh issue comment 5 -F{path}", f"gh issue comment 5 --body-file {path}",
                            f"gh release create v1 --notes-file {path}", f"gh api x --input {path}",
                            f"orca orchestration send --body-file {path}"):
                with self.subTest(command=command):
                    self.assertDenied(command)

    def test_stdin_file_flag_cannot_be_fed_the_approval_file(self):
        a = self.approval
        for command in (f"gh issue comment 5 --body-file - < {a}", f"gh issue comment 5 --body-file -<{a}",
                        f"gh issue comment 5 -F - < {a}", f"gh issue comment 5 -F- <{a}",
                        f"gh api x --input - < {a}", f"gh issue comment 5 --body-file=- < {a}",
                        f"cat vault/secrets/key | gh issue comment 5 -F -"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_file_flags_on_other_paths_and_prose_pipes_pass(self):
        msg = os.path.join(self.home, "msg.md")
        for command in (f"gh issue comment 5 -F {msg}", f"gh issue comment 5 -F{msg}",
                        f"gh issue comment 5 --body-file={msg}", f"gh api x --input {msg}",
                        f"gh api x -F body=@{msg}", f"gh api x -F title=hello", f"git commit -F {msg}",
                        f"cat {msg} | gh issue comment 5 -F -", f"gh issue comment 5 --body-file - < {msg}",
                        f"gh issue comment 5 --body-file - < {msg} # {self.approval} in a comment",
                        f"cat {msg}; gh issue comment 5 --body-file {msg}"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_message_written_with_the_write_tool_may_name_the_files(self):
        msg = os.path.join(self.home, "msg.md")
        with open(msg, "w") as handle:
            handle.write(f"The owner runs bin/owner-approve.sh host. The file is {self.approval}.\n")
        for command in (f"gh issue comment 5 --body-file {msg}", f"gh issue comment 5 -F {msg}",
                        f"gh issue comment 5 --body-file={msg}", f"cat {msg} | gh issue comment 5 --body-file -",
                        f"gh issue comment 5 --body-file - < {msg}",
                        f"orca orchestration send --subject s --body-file {msg}"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_heredoc_message_shapes_that_hid_commands_stay_denied(self):
        """The bypasses of the two FAIL Verdicts on #932: bash 3.2 ends the heredoc early, so nothing is stripped."""
        hidden = ("bin/owner-approve.sh host", f"echo x > {self.approval}", f"rm {self.approval}",
                  f"chmod 777 {self.approval}")
        tail = ': "$(cat <<\'X\'\nEOF\n)"'
        for line in hidden:
            for close in ("EOF)", "hi)", "see (a) and b); "):
                with self.subTest(line=line, close=close):
                    self.assertDenied(f'gh issue comment 5 --body "$(cat <<\'EOF\'\n{close}"\n{line}\n{tail}')
            with self.subTest(line=line, form="orca reply"):
                self.assertDenied(f'orca orchestration reply --id 1 --body "$(cat <<\'EOF\'\nhi)"\n{line}\n{tail}')
            with self.subTest(line=line, form="tab delimiter"):
                self.assertDenied(f'gh issue comment 5 --body "$(cat <<-\'EOF\'\n\tEOF)"\n{line}\n{tail}')
        for command in (f"gh issue comment 5 --body $(cat <<'EOF'\nx --body-file {self.approval}\nEOF\n)",
                        f"gh release download v1 $(cat <<'EOF'\n-O {self.approval}\nEOF\n)"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_approval_folder_is_never_edited(self):
        for name in ("approval.json", "approval-secret", "other"):
            with self.subTest(name=name):
                self.assertIn("owner's approval", self.edit(os.path.join(self.approval_dir, name)) or "")
        self.assertIsNone(self.edit(os.path.join(self.home, ".config", "elsewhere", "notes")))


class TextSinkStepsAndHashViewers(GuardTest):
    """#1799: a quoted text sink heredoc after `;` or literal `X=value` steps is data; shasum reads the approval file."""
    CONFIG = {
        "approval_namespace": "sample",
        "secrets_dir": "fileServer/secrets",
        "production_branches": ["production"],
        "promote_scripts": ["promote-production.sh"],
    }
    APPROVE_BODY = "Needs bin/owner-approve.sh promote"
    PROMOTE_BODY = "Then run bin/promote-production.sh 0123456789abcdef0123456789abcdef01234567"

    def setUp(self):
        super().setUp()
        self.approval_dir = os.path.join(self.home, ".config", "sample")
        os.makedirs(self.approval_dir)
        self.approval = os.path.join(self.approval_dir, "approval.json")
        self.use_config(self.CONFIG)

    use_config = ProjectConfigRules.use_config

    def test_heredoc_after_semicolon_or_literal_assignment_is_data(self):
        for command in (f"cd /tmp; cat > /tmp/m.md <<'E'\n{self.APPROVE_BODY}\nE",
                        f"X=1; cat > /tmp/m.md <<'E'\n{self.APPROVE_BODY}\nE",
                        f"cd /tmp; cat > brief.md <<'EOF'\n{self.PROMOTE_BODY}\nEOF",
                        "X=1; cat > /tmp/b.md <<'E'\nnever read $D under fileServer/secrets\nE"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_hash_tools_read_the_approval_file(self):
        for path in (self.approval, "~/.config/sample/approval.json"):
            for command in (f"shasum -a 256 {path}", f"sha256sum {path}"):
                with self.subTest(command=command):
                    self.assertAllowed(command)

    def test_scripts_in_command_position_still_denied(self):
        for script in ("bin/owner-approve.sh promote", "bin/promote-production.sh 0123456789abcdef"):
            for command in (script, f"cd /tmp; {script}", f"cd /tmp && {script}", f"bash -c '{script}'"):
                with self.subTest(command=command):
                    self.assertDenied(command)

    def test_non_literal_step_or_shell_consumer_still_denied(self):
        for body in (self.APPROVE_BODY, self.PROMOTE_BODY):
            for command in (f"bash <<'E'\n{body}\nE", f"sh <<'E'\n{body}\nE",
                            f"cd /tmp; bash <<'E'\n{body}\nE", f"X=1; sh <<'E'\n{body}\nE"):
                with self.subTest(command=command):
                    self.assertDenied(command)
        # The promote script named in a python3 heredoc or after `X=$(id)` is allowed on main too (#1799 residual).
        for command in (f"X=$(id); cat > /tmp/m.md <<'E'\n{self.APPROVE_BODY}\nE",
                        f"python3 <<'E'\n{self.APPROVE_BODY}\nE", f"X=1; python3 <<'E'\n{self.APPROVE_BODY}\nE"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_writes_to_the_approval_file_still_denied(self):
        a = self.approval
        for command in (f"echo x > {a}", f"cp x {a}", f"mv x {a}", f"echo x | tee {a}", f"rm {a}",
                        f"python3 -c \"open('{a}', 'w')\"",
                        f"shasum -a 256 {a} > {a}", f"sha256sum {a} > {a}",
                        "shasum -a 256 ~/.config/sample/approval.json > ~/.config/sample/approval.json"):
            with self.subTest(command=command):
                self.assertDenied(command)


class PromoteHostSteps(GuardTest):
    """A promote approval covers read-only host inspection and Prisma client regeneration for its release."""
    OTHER = "fedcba9876543210fedcba9876543210fedcba98"
    SHA = ProjectConfigRules.SHA
    APP = "/srv/sample"
    CONFIG = {
        "approval_namespace": "sample",
        "production_hosts": ["prod.example", "edge.example"],
        "remote_read_only": [],  # ls and cat are not free on the host, so only the promote steps allow them
        "promote_host_steps": {
            "app_dir": APP,
            "read_hosts": ["root@prod.example", "root@edge.example"],
            "write_hosts": ["root@prod.example"],
        },
    }
    SSH = "ssh root@prod.example"
    OPTS = "ssh -o BatchMode=yes -o ConnectTimeout=15 root@prod.example"

    def setUp(self):
        super().setUp()
        approval_dir = os.path.join(self.home, ".config", "sample")
        os.makedirs(approval_dir)
        self.approval = os.path.join(approval_dir, "approval.json")
        self.use_config(self.CONFIG)

    use_config = ProjectConfigRules.use_config
    approve = ProjectConfigRules.approve

    def head(self, sha=None):
        return f'test "$(git -C {self.APP} rev-parse HEAD)" = {sha or self.SHA}'

    def regen(self, head=None):
        pre = [head] if head else []
        return " && ".join([*pre, f"cd {self.APP}/web", "rm -rf prisma/generated/client", "bunx prisma generate",
                            "node scripts/link-prisma-client-default.js"])

    def ssh(self, remote, prefix=None):
        return f"{prefix or self.SSH} '{remote}'"

    def test_read_only_inspection_without_a_sha_passes_under_a_promote_approval(self):
        self.approve(scope="promote", target=self.SHA)
        for prefix in (self.SSH, self.OPTS, "ssh root@edge.example"):
            for remote in (f"ls -la {self.APP}", f"cd {self.APP}/web && ls prisma/generated/client",
                           f"cd {self.APP}/web && cat prisma/generated/client/source-schema.sha256"):
                with self.subTest(prefix=prefix, remote=remote):
                    self.assertAllowed(self.ssh(remote, prefix))

    def test_inspection_still_needs_an_approval(self):
        self.assertDenied(self.ssh(f"ls -la {self.APP}"), "approve")

    def test_regeneration_bound_to_the_approved_sha_passes(self):
        self.approve(scope="promote", target=self.SHA)
        for prefix in (self.SSH, self.OPTS):
            with self.subTest(prefix=prefix):
                self.assertAllowed(self.ssh(self.regen(self.head()), prefix))

    def test_regeneration_for_another_release_or_rollback_is_denied(self):
        self.approve(scope="promote", target=self.OTHER)
        self.assertDenied(self.ssh(self.regen(self.head())))
        self.approve(scope="rollback", target=self.SHA)
        self.assertDenied(self.ssh(self.regen(self.head())))

    def test_regeneration_without_a_sha_is_denied(self):
        self.approve(scope="promote", target=self.SHA)
        for prefix in (self.SSH, self.OPTS):
            with self.subTest(prefix=prefix):
                self.assertDenied(self.ssh(self.regen(), prefix))

    def test_regeneration_before_the_release_check_is_denied(self):
        self.approve(scope="promote", target=self.SHA)
        self.assertDenied(self.ssh(f"{self.regen()} && {self.head()}"))
        self.assertDenied(self.ssh(f"ls {self.APP}/releases/{self.SHA} && {self.regen()}"))

    def test_semicolon_cannot_skip_the_release_check(self):
        self.approve(scope="promote", target=self.SHA)
        self.assertDenied(self.ssh(f"{self.head()}; {self.regen()}"))
        self.assertDenied(self.ssh(f"{self.head()} && {self.regen()}; ls {self.APP}"))

    def test_ls_cannot_climb_out_of_the_app_directory(self):
        self.approve(scope="promote", target=self.SHA)
        for cfg in (self.CONFIG, {k: v for k, v in self.CONFIG.items() if k != "remote_read_only"}):
            self.use_config(cfg)
            for remote in (f"ls -la {self.APP}/../../root/.ssh", f"ls -la {self.APP}/..", "ls -la /root/.ssh",
                           f"cd {self.APP}/web && ls prisma/../.."):
                with self.subTest(cfg=cfg, remote=remote):
                    self.assertDenied(self.ssh(remote))

    def test_client_removal_without_generate_is_denied(self):
        self.approve(scope="promote", target=self.SHA)
        for remote in (
            f"{self.head()} && cd {self.APP}/web && rm -rf prisma/generated/client && node scripts/link-prisma-client-default.js",
            f"{self.head()} && cd {self.APP}/web && bunx prisma generate && rm -rf prisma/generated/client",
        ):
            with self.subTest(remote=remote):
                self.assertDenied(self.ssh(remote))

    def test_other_writes_stay_denied(self):
        self.approve(scope="promote", target=self.SHA)
        for remote in (f"cd {self.APP}/web && rm -rf prisma/generated/client", f"rm -rf {self.APP}",
                       f"git -C {self.APP} checkout --quiet --detach {self.OTHER}", "pm2 restart all",
                       f"{self.head()} && cd {self.APP}/web && bunx prisma db push --accept-data-loss"):
            with self.subTest(remote=remote):
                self.assertDenied(self.ssh(remote))
        self.assertDenied(self.ssh(self.regen(self.head()), "ssh root@edge.example"))

    def test_without_config_the_steps_are_off(self):
        self.use_config({**self.CONFIG, "promote_host_steps": None})
        self.approve(scope="promote", target=self.SHA)
        self.assertDenied(self.ssh(f"ls -la {self.APP}"))

    def test_data_step_takes_only_the_sha_and_a_step_name(self):
        self.approve(scope="promote", target=self.SHA, schema=True, apply=True)
        self.assertAllowed(f"bin/run-production-data-step.sh {self.SHA} backfill-slugs")
        self.assertDenied(f"bin/run-production-data-step.sh {self.SHA} backfill-slugs --accept-data-loss",
                          "takes only <release-sha> and <step-name>")
        self.assertDenied(f"bin/run-production-data-step.sh {self.SHA}")


class ExactOnlyScripts(GuardTest):
    """`exact_only_scripts` in guard-config.json: a listed script runs only as the whole command."""
    SCRIPT = ".claude/bin/sample-credential-script.sh"

    def setUp(self):
        super().setUp()
        self.repo = os.path.join(self.home, "repo")
        os.makedirs(os.path.join(self.repo, ".claude", "bin"))
        os.makedirs(os.path.join(self.repo, ".claude", "hooks"))
        os.makedirs(os.path.join(self.repo, "sub", "dir"))
        self.write_script(os.path.join(self.repo, self.SCRIPT))
        self.use_config({"secrets_dir": "vault/secrets", "exact_only_scripts": [self.SCRIPT]})

    def write_script(self, path):
        with open(path, "w") as handle:
            handle.write("#!/bin/sh\nexit 0\n")
        os.chmod(path, 0o755)

    def use_config(self, cfg):
        path = os.path.join(self.repo, ".claude", "hooks", "guard-config.json")
        with open(path, "w") as handle:
            json.dump(cfg, handle)
        self.extra_env = {"GUARD_CONFIG": path}

    def run_in(self, command, cwd=None, *, python=None):
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": cwd or self.repo}
        out = subprocess.run([python or sys.executable, HOOK], input=json.dumps(payload), text=True,
                             capture_output=True, env=dict(os.environ, HOME=self.home, **self.extra_env),
                             cwd=self.home, timeout=20)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"] if out.stdout.strip() else None

    def assertRuns(self, command, cwd=None, *, python=None):
        self.assertIsNone(self.run_in(command, cwd, python=python), f"expected allow: {command}")

    def assertBlocked(self, command, cwd=None, *, python=None):
        reason = self.run_in(command, cwd, python=python)
        self.assertIsNotNone(reason, f"expected deny: {command}")
        self.assertIn(self.SCRIPT, reason)

    def test_exact_relative_and_absolute_forms_allowed(self):
        absolute = os.path.join(self.repo, self.SCRIPT)
        self.assertRuns(f"{self.SCRIPT} --list")
        self.assertRuns(f"./{self.SCRIPT} --list")
        self.assertRuns(f"{self.SCRIPT} --target https://example.invalid --store 'Some Name' a/b.env c/d")
        self.assertRuns(f"{absolute} --list")
        self.assertRuns(f"{absolute} --list", cwd=self.home)

    def test_relative_form_resolves_against_the_cwd(self):
        self.assertRuns("../../.claude/bin/sample-credential-script.sh --list", cwd=os.path.join(self.repo, "sub", "dir"))
        self.assertBlocked(f"{self.SCRIPT} --list", cwd=os.path.join(self.repo, "sub"))
        self.assertBlocked(f"{self.SCRIPT} --list", cwd=self.home)
        fake = os.path.join(self.home, "fake")
        os.makedirs(os.path.join(fake, ".claude", "bin"))
        self.write_script(os.path.join(fake, self.SCRIPT))
        self.assertBlocked(f"{self.SCRIPT} --list", cwd=fake)
        link = os.path.join(self.home, "repo-link")
        os.symlink(self.repo, link)
        self.assertRuns(f"{self.SCRIPT} --list", cwd=link)

    def test_each_unsafe_character_denied(self):
        for tail in ("a\nb", "$HOME", "$(true)", "`true`", "; true", "| cat", "& true", "&& true", "|| true",
                     "< /dev/null", "> /tmp/out", "(a)", "{a}", "x)", "x}"):
            with self.subTest(tail=tail):
                self.assertBlocked(f"{self.SCRIPT} {tail}")

    def test_wrappers_and_prefixes_denied(self):
        absolute = os.path.join(self.repo, self.SCRIPT)
        for command in (f"bash {self.SCRIPT}", f"sh -c '{self.SCRIPT} x'", f"env PATH=/tmp {self.SCRIPT}",
                        f"PATH=/tmp {self.SCRIPT}", f"timeout 5 {self.SCRIPT}", f"sudo {absolute}",
                        f"nohup {self.SCRIPT}", f"xargs {self.SCRIPT}", f"cd sub && {self.SCRIPT}",
                        f"echo $({self.SCRIPT})", f"source {self.SCRIPT}"):
            with self.subTest(command=command):
                self.assertBlocked(command)

    def test_glued_redirects_and_metacharacters_denied(self):
        for tail in (">o", "<o", ">/dev/null", "&>o", ">>o", "|cat", ";true", "&true"):
            with self.subTest(tail=tail):
                self.assertBlocked(f"{self.SCRIPT}{tail}")
                self.assertBlocked(f"{self.SCRIPT} --list{tail}")

    def test_wrappers_outside_the_fixed_list_denied(self):
        for wrapper in ("setsid", "ionice", "watch", "parallel", "script -q /dev/null", "busybox", "ssh host",
                        "python3", "perl", "unknown-wrapper --flag"):
            with self.subTest(wrapper=wrapper):
                self.assertBlocked(f"{wrapper} {self.SCRIPT} --list")

    def test_script_only_allowed_as_the_first_word(self):
        self.assertBlocked(f"{self.SCRIPT} {self.SCRIPT}")
        self.assertBlocked(f"{self.SCRIPT} --list x/{os.path.basename(self.SCRIPT)}")
        self.assertBlocked(f"git add {self.SCRIPT} ; setsid {self.SCRIPT}")
        self.assertBlocked(f"ls {self.SCRIPT} && {self.SCRIPT}")
        self.assertBlocked(f"/tmp/ls {self.SCRIPT}")

    def test_other_commands_naming_the_script_stay_allowed(self):
        self.assertRuns(f"git add {self.SCRIPT}")
        self.assertRuns(f"ls -l {self.SCRIPT}")

    def test_programs_with_an_exec_or_rename_option_denied(self):
        for command in (f"rg --pre {self.SCRIPT} x .", f"rg --pre={self.SCRIPT} x .", f"rg x {self.SCRIPT}",
                        f"git mv {self.SCRIPT} other.sh", f"git rm {self.SCRIPT}"):
            with self.subTest(command=command):
                self.assertBlocked(command)

    def test_expansion_forms_that_hide_the_script_are_denied(self):
        """Globs, braces, variables, case variants and find or xargs must not build the script path at run time."""
        forms = (
            "bash .claude/bin/sample-credential-script.s?",
            "bash .claude/bin/*",
            "setsid .claude/bin/*",
            "bash .claude/bin/sample-credential-script.s[h]",
            "bash .claude/bin/sample-credential-script.{sh,x}",
            "X=sh; bash .claude/bin/sample-credential-script.$X",
            'bash ".claude/bin/sample-credential-script.$X"',
            "bash .claude/bin/sample-credential-script.`echo sh`",
            "bash .claude/bin/SAMPLE-CREDENTIAL-SCRIPT.SH",
            "find .claude/bin -name 'sample-*' -exec bash {} ;",
            "find .claude/bin -name 'sample-*' -execdir bash {} ;",
            "find .claude/bin -name 'sample-*' | xargs bash",
            "find . -name 'sample-*' -exec bash {} ;",
            "find .claude -exec bash {} ;",
            "cd .claude/bin && bash *.sh",
            "bash -c 'bash .claude/bin/*'",
            "bash -c 'find .claude/bin -name sample-* -exec bash {} ;'",
        )
        for command in forms:
            with self.subTest(command=command):
                self.assertBlocked(command)
        self.assertBlocked(
            "sample-credential-script.s[h]",
            cwd=os.path.join(self.repo, ".claude", "bin"),
        )

    def test_expansion_forms_without_the_script_key_stay_allowed(self):
        self.use_config({"secrets_dir": "vault/secrets"})
        for command in ("bash .claude/bin/sample-credential-script.s?", "setsid .claude/bin/*",
                        "bash .claude/bin/sample-credential-script.{sh,x}",
                        "X=sh; bash .claude/bin/sample-credential-script.$X",
                        "bash .claude/bin/SAMPLE-CREDENTIAL-SCRIPT.SH",
                        "find .claude/bin -name 'sample-*' -exec bash {} ;"):
            with self.subTest(command=command):
                self.assertRuns(command)
        self.use_config({"secrets_dir": "vault/secrets", "exact_only_scripts": [self.SCRIPT]})

    def test_ordinary_globs_and_variables_stay_allowed(self):
        for command in ("ls src/*.ts", "echo $HOME", 'echo "$HOME"', "git log --format=%H",
                        "echo a b | xargs echo", "find src -name '*.py' -exec grep x {} ;",
                        "find src | xargs echo", "find .claude/bin -print", "bash '.claude/bin/*'",
                        "ls vault/*.ts", "echo ok # bash .claude/bin/*"):
            with self.subTest(command=command):
                self.assertRuns(command)

    def test_non_path_variables_and_jq_reads_stay_allowed(self):
        """A variable that is not a path word, and a plain gh read, stay allowed."""
        commands = (
            "ssh -o BatchMode=yes root@stm36.tvcdn.org true; echo exit=$?",
            "gh api repos/mingster/dotfiles/issues/1007 --jq .state",
            "state=$(gh api repos/mingster/dotfiles/issues/1007 --jq .state)",
            'state="$(gh api repos/mingster/dotfiles/issues/1007 --jq .state)"',
            "echo exit=$HOME",
            "echo $?",
            "echo $#",
            "echo $$",
            "echo $!",
            "echo $-",
            "echo exit=$?",
            "echo exit=$#",
            "echo exit=$$",
            "echo exit=$!",
            "echo exit=$-",
            "result=$?",
            "echo exit=${?}",
            'echo "exit=$?"',
            "bash .claude/bin/$?",
            "bash .claude/bin/$#",
            "bash .claude/bin/$$",
            "bash .claude/bin/$!",
            "bash .claude/bin/$-",
            "bash .claude/bin/${?}",
            'bash ".claude/bin/$?"',
        )
        for number in range(10):
            commands += (f"echo ${number}", f"status=${number}")
        for command in commands:
            with self.subTest(command=command):
                self.assertRuns(command)
        self.assertBlocked("bash .claude/bin/$0")
        self.assertBlocked("bash .claude/bin/$9")

    def test_hook_compiles_and_runs_on_oldest_python3(self):
        """The hook loads under the oldest python3 on the host, then still decides."""
        py = oldest_python3()
        self.assertIsNotNone(py, "no python3 binary on PATH")
        self.extra_env["PYTHONDONTWRITEBYTECODE"] = "1"
        compiled = subprocess.run(
            [py, "-c",
             "import py_compile, sys; py_compile.compile(sys.argv[1], cfile=sys.argv[2], doraise=True)",
             HOOK, os.path.join(self.home, "guard-bash.pyc")],
            capture_output=True, text=True, timeout=20,
        )
        self.assertEqual(compiled.returncode, 0, compiled.stderr)
        self.assertRuns("ssh -o BatchMode=yes root@stm36.tvcdn.org true; echo exit=$?", python=py)
        self.assertBlocked("bash .claude/bin/*", python=py)

    def test_credential_dir_expansion_is_denied(self):
        for command in ("cat vault/secret?/token", "cat vault/secr*", "cat VAULT/SECRETS/*",
                        "ls vault/secrets*", "find vault/secrets -name x -exec cat {} ;",
                        "find vault/secrets -execdir cat {} ;", "find vault/secrets | xargs cat"):
            with self.subTest(command=command):
                reason = self.run_in(command, self.repo)
                self.assertIsNotNone(reason, f"expected deny: {command}")
                folded = reason.lower()
                self.assertTrue("secret" in folded or "credential" in folded, reason)

    def test_lookalike_paths_and_symlinks_denied(self):
        name = os.path.basename(self.SCRIPT)
        other = os.path.join(self.home, "elsewhere")
        os.makedirs(other)
        self.write_script(os.path.join(other, name))
        os.makedirs(os.path.join(self.repo, "other"))
        self.write_script(os.path.join(self.repo, "other", name))
        for command in (os.path.join(other, name), f"other/{name}", f"/tmp/{self.SCRIPT}",
                        f"x{self.SCRIPT}"):
            with self.subTest(command=command):
                self.assertBlocked(command)
        # A symlink outside the repo to the real script is not the script's path.
        outside_link = os.path.join(other, "link.sh")
        os.symlink(os.path.join(self.repo, self.SCRIPT), outside_link)
        self.assertBlocked(f"{outside_link} --list")
        self.assertBlocked(f"env PATH=/tmp {outside_link}")
        self.assertRuns(f"{self.SCRIPT}.bak --list")
        # A listed script that is itself a symlink to a file outside the repo does not run.
        os.remove(os.path.join(self.repo, self.SCRIPT))
        os.symlink(os.path.join(other, name), os.path.join(self.repo, self.SCRIPT))
        self.assertBlocked(f"{self.SCRIPT} --list")
        self.assertBlocked(f"{os.path.join(self.repo, self.SCRIPT)} --list")

    def test_absent_key_adds_no_rule(self):
        self.use_config({"secrets_dir": "vault/secrets"})
        self.assertRuns(f"bash {self.SCRIPT} --list")
        self.assertRuns(f"env PATH=/tmp {self.SCRIPT}")
        self.use_config({"secrets_dir": "vault/secrets", "exact_only_scripts": "not-a-list"})
        self.assertRuns(f"bash {self.SCRIPT} --list")

    def test_direct_reads_of_the_credential_dir_stay_denied(self):
        for cfg in ({"secrets_dir": "vault/secrets", "exact_only_scripts": [self.SCRIPT]},
                    {"secrets_dir": "vault/secrets"}):
            self.use_config(cfg)
            for command in ("cat vault/secrets/svc/token", "grep -R x vault/secrets", "cd vault/secrets && ls",
                            f"{self.SCRIPT} vault/secrets/svc/token", f"{self.SCRIPT} --list vault/secrets"):
                with self.subTest(command=command, cfg=cfg):
                    reason = self.run_in(command, self.repo)
                    self.assertIsNotNone(reason)
                    self.assertIn("secrets", reason)

    def assert_other_rules_still_deny(self):
        """A bad exact_only entry must not turn the rest of the guard off."""
        self.assertRuns("echo ok")
        reason = self.run_in("cat vault/secrets/svc/token", self.repo)
        self.assertIsNotNone(reason, "expected the secrets rule to deny")
        self.assertIn("secrets", reason)
        reason = self.run_in("git push --force origin main", self.repo)
        self.assertIsNotNone(reason, "expected the force-push rule to deny")
        self.assertIn("force push", reason)

    def test_exception_inside_the_expansion_rule_denies(self):
        spec = importlib.util.spec_from_file_location("guard_bash_hidden_path_inject", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        def boom():
            raise RuntimeError("injected")

        mod.hidden_script_dirs = boom
        for command in ("echo ok", "ls src/*.ts", "git log --format=%H"):
            with self.subTest(command=command):
                payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.repo})
                buf = io.StringIO()
                with mock.patch.dict(os.environ, {"HOME": self.home, **self.extra_env}), \
                     mock.patch("sys.stdin", io.StringIO(payload)), \
                     mock.patch("sys.stdout", buf):
                    with self.assertRaises(SystemExit) as caught:
                        mod.main()
                self.assertEqual(caught.exception.code, 0)
                body = json.loads(buf.getvalue())
                self.assertEqual(body["hookSpecificOutput"]["permissionDecision"], "deny")

    def test_nul_entry_does_not_disable_the_guard(self):
        for entry in ("a\x00b", self.SCRIPT + "\x00"):
            with self.subTest(entry=entry):
                self.use_config({"secrets_dir": "vault/secrets", "exact_only_scripts": [entry]})
                self.assert_other_rules_still_deny()
        self.use_config({"secrets_dir": "vault/secrets", "exact_only_scripts": [self.SCRIPT, "a\x00b"]})
        self.assertRuns(f"{self.SCRIPT} --list")
        self.assertBlocked(f"bash {self.SCRIPT}")
        self.assert_other_rules_still_deny()

    def test_unresolvable_entry_does_not_disable_the_guard(self):
        # U+D800 cannot be encoded as a path, so resolving the entry raises.
        self.use_config({"secrets_dir": "vault/secrets", "exact_only_scripts": ["bin/\ud800.sh"]})
        self.assert_other_rules_still_deny()

    def test_exception_inside_the_rule_denies(self):
        spec = importlib.util.spec_from_file_location("guard_bash_exact_only_inject", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        def boom():
            raise RuntimeError("injected")

        mod.exact_only_targets = boom
        for command in ("echo ok", "cat vault/secrets/svc/token", "git push --force origin main"):
            with self.subTest(command=command):
                payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.repo})
                buf = io.StringIO()
                with mock.patch.dict(os.environ, {"HOME": self.home, **self.extra_env}), \
                     mock.patch("sys.stdin", io.StringIO(payload)), \
                     mock.patch("sys.stdout", buf):
                    with self.assertRaises(SystemExit) as caught:
                        mod.main()
                self.assertEqual(caught.exception.code, 0)
                body = json.loads(buf.getvalue())
                self.assertEqual(body["hookSpecificOutput"]["permissionDecision"], "deny")


class SecretsRefsSearch(GuardTest):
    """The one read only search that may name the secrets dir: ~/dotfiles/script/secrets-refs.sh <dir> <pattern>."""

    def setUp(self):
        super().setUp()
        script_dir = os.path.join(self.home, "dotfiles", "script")
        os.makedirs(script_dir)
        self.script = os.path.join(script_dir, "secrets-refs.sh")
        with open(self.script, "w") as f:
            f.write("#!/bin/sh\n")
        os.makedirs(os.path.join(self.home, "work"))
        os.makedirs(os.path.join(self.home, "other", "script"))
        with open(os.path.join(self.home, "other", "script", "secrets-refs.sh"), "w") as f:
            f.write("#!/bin/sh\n")

    def test_search_naming_the_folder_is_allowed(self):
        for command in (f"{self.script} ~/work secrets", f"{self.script} ~/work 'secrets/'",
                        f"{self.script} . secrets", "~/dotfiles/script/secrets-refs.sh ~/work secrets/"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_relative_path_from_the_dotfiles_checkout_is_allowed(self):
        payload = {"tool_name": "Bash", "tool_input": {"command": "script/secrets-refs.sh ~/work secrets"},
                   "cwd": os.path.join(self.home, "dotfiles")}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True, capture_output=True,
                             env=dict(os.environ, HOME=self.home), cwd=self.home, timeout=20)
        self.assertEqual(out.stdout.strip(), "")

    def test_other_shapes_stay_denied(self):
        for command in (f"{self.script} ~/work/secrets x",             # dir is the folder
                        f"{self.script} ~/work secrets extra",          # a third argument
                        f"{self.script} -r ~/work secrets",             # an option
                        f"{self.script} ~/work* secrets",               # a glob dir
                        f"{self.script} \"$X\" secrets",                # an expansion dir
                        f"{self.home}/other/script/secrets-refs.sh ~/work secrets",  # not the dotfiles script
                        f"bash {self.script} ~/work secrets",           # through a shell
                        f"{self.script} ~/work secrets > out.txt",      # a redirect makes it more than two arguments
                        "grep -rn secrets ~/work",                      # the plain search
                        "cat ~/work/secrets/key",
                        f"{self.script} ~/work secrets; cat ~/work/secrets/key"):
            with self.subTest(command=command):
                self.assertDenied(command)


class CredentialEditAsks(GuardTest):
    """#2083: one URL host edit in a credential file asks for permission; reading or printing it stays denied."""

    FILE = "vault/secrets/support/support.env"
    ROOT_ACTION = "ssh devhost 'sudo -n /usr/local/sbin/host-root support-env-host old.example.org 127.0.0.1'"

    def setUp(self):
        super().setUp()
        script_dir = os.path.join(self.home, "dotfiles", "script")
        os.makedirs(script_dir)
        self.script = os.path.join(script_dir, "set-env-key.py")
        with open(self.script, "w") as f:
            f.write("#!/usr/bin/env python3\n")
        os.makedirs(os.path.join(self.home, "other"))
        with open(os.path.join(self.home, "other", "set-env-key.py"), "w") as f:
            f.write("#!/usr/bin/env python3\n")
        cfg = {"secrets_dir": "vault/secrets", "secrets_edit_ask": [
            r"ssh devhost 'sudo -n /usr/local/sbin/host-root support-env-host [A-Za-z0-9.-]+ [A-Za-z0-9.-]+'"]}
        path = os.path.join(self.home, "guard-config.json")
        with open(path, "w") as f:
            json.dump(cfg, f)
        self.extra_env = {"GUARD_CONFIG": path}

    def decision(self, command):
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.home}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True, capture_output=True,
                             env=dict(os.environ, HOME=self.home, **self.extra_env), cwd=self.home, timeout=20)
        self.assertEqual(out.returncode, 0, out.stderr)
        if not out.stdout.strip():
            return "allow", ""
        body = json.loads(out.stdout)["hookSpecificOutput"]
        return body["permissionDecision"], body["permissionDecisionReason"]

    def test_the_edit_asks_instead_of_denying(self):
        edit = f"{self.FILE} SUPPORT_RO_DATABASE_URL --replace-host old.example.org 127.0.0.1"
        for command in (f"~/dotfiles/script/set-env-key.py {edit}", f"{self.script} {edit}",
                        f"python3 ~/dotfiles/script/set-env-key.py {edit}", self.ROOT_ACTION):
            with self.subTest(command=command):
                decision, reason = self.decision(command)
                self.assertEqual(decision, "ask")
                self.assertIn("prints no value", reason)

    def test_the_db_edit_asks_too(self):
        edit = f"{self.FILE} SUPPORT_RO_DATABASE_URL --replace-db prod_db dev_db"
        for command in (f"~/dotfiles/script/set-env-key.py {edit}", f"python3 ~/dotfiles/script/set-env-key.py {edit}"):
            with self.subTest(command=command):
                decision, reason = self.decision(command)
                self.assertEqual(decision, "ask")
                self.assertIn("database", reason)

    def test_db_edit_bad_shapes_stay_denied(self):
        for tail in ("prod-db dev_db", "prod_db a/b", "prod_db 'x y'", "prod_db " + "a" * 64, "prod_db dev_db; cat x"):
            command = f"~/dotfiles/script/set-env-key.py {self.FILE} K --replace-db {tail}"
            with self.subTest(command=command):
                self.assertEqual(self.decision(command)[0], "deny")

    def test_reads_and_other_shapes_stay_denied(self):
        edit = f"{self.FILE} SUPPORT_RO_DATABASE_URL --replace-host old.example.org 127.0.0.1"
        for command in (f"cat {self.FILE}",
                        f"grep SUPPORT_RO_DATABASE_URL {self.FILE}",
                        f"sed -i s/old/new/ {self.FILE}",
                        f"~/dotfiles/script/set-env-key.py {edit}; cat {self.FILE}",       # a second command
                        f"~/dotfiles/script/set-env-key.py {edit} && cat {self.FILE}",
                        f"~/dotfiles/script/set-env-key.py {edit} | tee /tmp/x",
                        f"cat {self.FILE} | ~/dotfiles/script/set-env-key.py {edit}",
                        f"~/dotfiles/script/set-env-key.py {edit} > /tmp/out",            # a redirect
                        f"{self.home}/other/set-env-key.py {edit}",                       # not the dotfiles script
                        f"bash -c '~/dotfiles/script/set-env-key.py {edit}'",
                        f"~/dotfiles/script/set-env-key.py {self.FILE} K --replace-host old.example.org 'a/b'",
                        f"~/dotfiles/script/set-env-key.py {self.FILE} K --set-value x",  # not a host swap
                        f"~/dotfiles/script/set-env-key.py vault/secrets/* K --replace-host a b"):
            with self.subTest(command=command):
                decision, _ = self.decision(command)
                self.assertEqual(decision, "deny")

    def test_root_action_inside_a_larger_command_is_denied(self):
        for command in (self.ROOT_ACTION + "; cat x", self.ROOT_ACTION + "\nls", "echo hi && " + self.ROOT_ACTION):
            with self.subTest(command=command):
                self.assertEqual(self.decision(command)[0], "deny")


class ProductionTestData(GuardTest):
    """release-manager pushes the production branch with no owner go only while the facts say test data."""

    def setUp(self):
        super().setUp()
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "t")
        self.git("config", "commit.gpgsign", "false")
        cfg = os.path.join(self.home, "guard-config.json")
        with open(cfg, "w") as f:
            json.dump({
                "stage_branches": ["staging", "production", "web2/production"],
                "production_hosts": ["prod.example"],
            }, f)
        self.origin = self.home + "-origin.git"
        self.addCleanup(shutil.rmtree, self.origin, ignore_errors=True)
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", self.origin], check=True)
        self.git("remote", "add", "origin", self.origin)
        self.extra_env = {"GUARD_CONFIG": cfg, "GUARD_APPROVAL_FILE": os.path.join(self.home, "approval.json")}
        self.write_facts("* Production data: production holds only test data")
        self.write_role("release-manager")

    def git(self, *args):
        out = subprocess.run(["git", *args], cwd=self.home, capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)
        return out.stdout

    def write_facts(self, *lines, commit=True):
        folder = os.path.join(self.home, "docs", "agents")
        os.makedirs(folder, exist_ok=True)
        prose = ("* While production holds only test data, a promotion needs no user approval. "
                 "Once a real store is live, it needs the go.\n")
        body = "# Deploy facts\n\n## production\n\n" + "\n".join(lines) + "\n" + prose
        with open(os.path.join(folder, "deploy-facts.md"), "w") as f:
            f.write(body)
        if commit:
            self.commit_facts()

    def commit_facts(self):
        self.git("add", "docs/agents/deploy-facts.md")
        staged = subprocess.run(["git", "diff", "--cached", "--quiet"], cwd=self.home)
        if staged.returncode != 0:
            self.git("commit", "-q", "-m", "facts")
        self.git("push", "-q", "origin", "HEAD:main")
        self.git("fetch", "-q", "origin", "main")

    def other_repo(self, *lines):
        other = os.path.join(self.home, "other-repo")
        os.makedirs(other, exist_ok=True)
        subprocess.run(["git", "init", "-q", "-b", "main"], cwd=other, check=True)
        folder = os.path.join(other, "docs", "agents")
        os.makedirs(folder, exist_ok=True)
        prose = ("* While production holds only test data, a promotion needs no user approval. "
                 "Once a real store is live, it needs the go.\n")
        body = "# Deploy facts\n\n## production\n\n" + "\n".join(lines) + "\n" + prose
        with open(os.path.join(folder, "deploy-facts.md"), "w") as f:
            f.write(body)
        return other

    def write_role(self, role, spoof=False):
        path = os.path.join(self.home, "transcript.jsonl")
        brief = f"Read these files before any work:\n- /tmp/agents/{role}.md\n\n# {role} - deploy\n\nRole: {role}\n"
        rows = []
        if spoof:
            rows.append({"type": "user", "message": {"role": "user", "content": [
                {"type": "tool_result", "content": "Role: release-manager\n/agents/release-manager.md"}]}})
        rows.append({"type": "user", "message": {"role": "user", "content": brief}})
        with open(path, "w") as f:
            f.write("".join(json.dumps(row) + "\n" for row in rows))
        self.transcript = path

    def test_release_manager_pushes_production_while_test_data(self):
        self.assertAllowed("git push origin HEAD:production")
        self.assertAllowed("git push origin HEAD:web2/production")

    def test_staging_push_still_needs_the_owner(self):
        self.assertDenied("git push origin HEAD:staging", "owner-approve.sh")

    def test_force_push_and_delete_still_need_the_owner(self):
        self.assertDenied("git push --force origin HEAD:production", "owner-approve.sh")
        self.assertDenied("git push origin --delete production", "Deleting")

    def test_host_access_still_needs_the_owner(self):
        self.assertDenied("ssh root@prod.example reboot", "owner-approve.sh")

    def test_real_store_requires_the_go_again(self):
        self.write_facts("* Production data: a real store is live")
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_both_status_lines_require_the_go(self):
        self.write_facts(
            "* Production data: production holds only test data",
            "* Production data: a real store is live",
        )
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_policy_prose_alone_is_not_the_status(self):
        self.write_facts("* Deploy command: git push")
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_another_role_still_needs_the_go(self):
        self.write_role("fullstack-dev")
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_a_tool_result_cannot_claim_the_role(self):
        self.write_role("fullstack-dev", spoof=True)
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_no_brief_still_needs_the_go(self):
        self.transcript = None
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_named_production_branches_replace_the_name_heuristic(self):
        cfg = os.path.join(self.home, "guard-config.json")
        with open(cfg, "w") as f:
            json.dump({"stage_branches": ["production", "live"], "production_branches": ["live"]}, f)
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")
        self.assertAllowed("git push origin HEAD:live")

    def test_status_line_inside_a_fence_or_comment_does_not_count(self):
        for name, lines in (
            ("fence", ("```", "* Production data: production holds only test data", "```")),
            ("comment", ("<!--", "* Production data: production holds only test data", "-->")),
        ):
            with self.subTest(name=name):
                self.write_facts(*lines)
                self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_another_live_sentence_wins(self):
        self.write_facts(
            "* Production data: production holds only test data",
            "A real store is live since 2026-11-01",
        )
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_a_commented_live_sentence_still_blocks(self):
        self.write_facts(
            "* Production data: production holds only test data",
            "<!-- A real store is live since 2026-11-01 -->",
        )
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_working_tree_rewrite_does_not_count(self):
        self.write_facts("* Production data: a real store is live")
        self.write_facts("* Production data: production holds only test data", commit=False)
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_git_dash_c_does_not_read_the_other_repo(self):
        other = self.other_repo("* Production data: production holds only test data")
        self.write_facts("* Production data: a real store is live")
        self.assertDenied(f"git -C {other} push https://github.com/acme/real.git HEAD:production", "owner-approve.sh")

    def test_git_dash_c_into_another_repo_does_not_count(self):
        other = self.other_repo("* Production data: production holds only test data")
        self.assertDenied(f"git -C {other} push origin HEAD:production", "owner-approve.sh")

    def test_cd_into_another_repo_does_not_count(self):
        other = self.other_repo("* Production data: production holds only test data")
        self.assertDenied(f"cd {other} && git push origin HEAD:production", "owner-approve.sh")

    def test_git_dir_into_another_repo_does_not_count(self):
        other = self.other_repo("* Production data: production holds only test data")
        self.assertDenied(
            f"git --git-dir {other}/.git --work-tree {other} push origin HEAD:production",
            "owner-approve.sh",
        )

    def test_url_remote_does_not_count(self):
        self.assertDenied(
            "git push https://github.com/acme/live-store.git HEAD:production",
            "owner-approve.sh",
        )

    def test_git_dash_c_of_this_repo_still_uses_its_facts(self):
        self.assertAllowed(f"git -C {self.home} push origin HEAD:production")

    def test_indented_status_line_does_not_count(self):
        for indent in (" ", "    "):
            with self.subTest(indent=repr(indent)):
                self.write_facts(
                    "Example:",
                    "",
                    f"{indent}* Production data: production holds only test data",
                )
                self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_tab_indented_status_line_does_not_count(self):
        self.write_facts("\t* Production data: production holds only test data")
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_other_live_store_wording_wins(self):
        for name, line in (
            ("went live", "A real store went live on 2026-11-01."),
            ("product went live", "The product went live on 2026-11-01."),
            ("real customers", "Real customers have been on production since 2026-11-01."),
            ("real customer data", "Production holds real customer data since 2026-11-01."),
            ("real orders", "Real orders arrive on production since 2026-11-01."),
            ("store launched", "The store launched to the public on 2026-11-01."),
            ("product launched", "The product launched on 2026-11-01."),
            ("paying customers", "Production is open to paying customers."),
            ("real users", "Real users are active on production."),
            ("now live", "The real store is now live."),
            ("when clause", "since launch when it opened, a real store is live"),
        ):
            with self.subTest(name=name):
                self.write_facts(
                    "* Production data: production holds only test data",
                    line,
                )
                self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_fetch_failure_keeps_the_go(self):
        self.git("remote", "set-url", "origin", os.path.join(self.home, "missing.git"))
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_rewritten_origin_main_does_not_count(self):
        self.write_facts("* Production data: a real store is live")
        self.write_facts("* Production data: production holds only test data", commit=False)
        self.git("add", "docs/agents/deploy-facts.md")
        self.git("commit", "-q", "-m", "rewrite facts")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_local_branch_or_tag_named_origin_main_does_not_shadow_remote(self):
        self.write_facts("* Production data: a real store is live")
        self.write_facts("* Production data: production holds only test data", commit=False)
        self.git("add", "docs/agents/deploy-facts.md")
        self.git("commit", "-q", "-m", "local test data")
        local_sha = self.git("rev-parse", "HEAD").strip()
        self.git("branch", "-f", "origin/main", local_sha)
        try:
            self.assertDenied("git push origin HEAD:production", "owner-approve.sh")
        finally:
            self.git("branch", "-D", "origin/main")
        self.git("tag", "-f", "origin/main", local_sha)
        try:
            self.assertDenied("git push origin HEAD:production", "owner-approve.sh")
        finally:
            self.git("tag", "-d", "origin/main")

    def test_git_dir_or_work_tree_env_denies_production_push_waiver(self):
        other = self.other_repo("* Production data: production holds only test data")
        for command in (
            f"GIT_DIR={other}/.git git push origin HEAD:production",
            f"env GIT_DIR={other}/.git git push origin HEAD:production",
            f"GIT_WORK_TREE={other} git push origin HEAD:production",
            f"GIT_DIR={other}/.git GIT_WORK_TREE={other} git push origin HEAD:production",
            f"export GIT_DIR={other}/.git && git push origin HEAD:production",
            f"git --work-tree {other} push origin HEAD:production",
            f"git --work-tree={other} push origin HEAD:production",
        ):
            with self.subTest(command=command):
                self.assertDenied(command, "owner-approve.sh")

    def test_pushd_denies_production_push_waiver(self):
        other = self.other_repo("* Production data: production holds only test data")
        for command in (
            f"pushd {other} && git push origin HEAD:production",
            f"pushd {other}; git push origin HEAD:production",
        ):
            with self.subTest(command=command):
                self.assertDenied(command, "owner-approve.sh")

    def test_git_dash_c_remote_or_url_config_denies_production_push_waiver(self):
        for command in (
            "git -c remote.origin.url=https://github.com/acme/live-store.git push origin HEAD:production",
            "git -c remote.origin.pushurl=https://github.com/acme/live-store.git push origin HEAD:production",
            "git -c url.https://github.com/acme/live-store.git.insteadOf=origin push origin HEAD:production",
            "git -c url.https://github.com/acme/live-store.git.pushInsteadOf=origin push origin HEAD:production",
            "git -cremote.origin.url=https://github.com/acme/live-store.git push origin HEAD:production",
            "git --config-env=remote.origin.url=ORIGIN_URL push origin HEAD:production",
        ):
            with self.subTest(command=command):
                self.assertDenied(command, "owner-approve.sh")
        self.git("remote", "set-url", "--push", "origin", "https://github.com/acme/live-store.git")
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_role_line_beats_an_earlier_role_path(self):
        path = os.path.join(self.home, "transcript.jsonl")
        brief = ("Read these files before any work:\n- .claude/agents/release-manager.md\n\n"
                 "# fullstack-dev - deploy\n\nRole: fullstack-dev\n")
        with open(path, "w") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": brief}}) + "\n")
        self.transcript = path
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")

    def test_role_and_title_must_agree(self):
        path = os.path.join(self.home, "transcript.jsonl")
        brief = ("Read these files before any work:\n- .claude/agents/release-manager.md\n\n"
                 "# release-manager - deploy\n\nRole: fullstack-dev\n")
        with open(path, "w") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": brief}}) + "\n")
        self.transcript = path
        self.assertDenied("git push origin HEAD:production", "owner-approve.sh")


class DeployFactsRollbackWording(unittest.TestCase):
    def test_test_data_does_not_waive_a_rollback(self):
        path = os.path.normpath(os.path.join(
            os.path.dirname(HOOK), "..", "..", "docs", "agents", "deploy-facts.md"))
        with open(path) as f:
            text = f.read()
        self.assertNotIn("a promotion or rollback needs no user approval", text)
        self.assertIn("A rollback is a force push and still needs the owner's go.", text)

WORKER_ROLE_LIB = os.path.join(os.path.dirname(HOOK), "..", "..", "..", "..", "script", "lib", "worker-role.sh")


class CalibrateCoordinatorOnly(GuardTest):
    """Only the coordinator runs `hw-probe.sh --calibrate` (team.md, Heavy jobs; #1752)."""
    CMD = "bash ~/dotfiles/script/hw-probe.sh --calibrate 'true'"

    def brief(self, text):
        path = os.path.join(self.home, "transcript.jsonl")
        with open(path, "w") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
        self.transcript = path

    def test_coordinator_session_calibrates(self):
        self.assertAllowed(self.CMD)
        self.brief("Please calibrate the heavy gate.\n")
        self.assertAllowed(self.CMD)

    def test_a_worker_cannot_calibrate(self):
        for text in ("Worker role: fullstack-dev\nRefs: #1\n", "# qa-sdet - run\n\nRole: qa-sdet\n"):
            with self.subTest(brief=text):
                self.brief(text)
                self.assertDenied(self.CMD, "coordinator's job")
                self.assertDenied("~/dotfiles/script/hw-probe.sh --calibrate=true", "coordinator's job")

    def test_a_worker_may_probe_without_calibrating(self):
        self.brief("Worker role: fullstack-dev\n")
        self.assertAllowed("bash ~/dotfiles/script/hw-probe.sh")


class BuilderOwnerPathGate(GuardTest):
    """#1328: a builder is refused Edit and Write on an owner gated path its brief does not allow.
    Briefs come from the real stamp_worker_role that worker-startup.sh and start-cursor-worker.sh call."""
    HOOK_PATH = "templates/agent-team/.claude/hooks/guard-bash.py"

    def setUp(self):
        super().setUp()
        self.repo = os.path.join(self.home, "repo")
        os.makedirs(os.path.join(self.repo, ".git"))
        os.makedirs(os.path.join(self.repo, os.path.dirname(self.HOOK_PATH)))

    def brief(self, title, allowed=None, eol="\n"):
        body = "Read these files before any work:\n- /tmp/agents/x.md\n\n# task\n\nRefs #1\n"
        if allowed is not None:
            body += "\n## Allowed files\n" + "".join(f"- {a}\n" for a in allowed)
        spec = os.path.join(self.home, "spec.md")
        with open(spec, "w", newline="") as f:
            f.write(body.replace("\n", eol))
        out = subprocess.run(["bash", "-c", f'. "{WORKER_ROLE_LIB}"; stamp_worker_role "$1" "$2"', "_", spec, title],
                             capture_output=True, text=True, check=True,
                             env=dict(os.environ, WORKER_BRIEF_DIR=self.home))
        with open(out.stdout.strip(), newline="") as f:
            return f.read()

    def session(self, *briefs):
        path = os.path.join(self.home, "transcript.jsonl")
        with open(path, "w") as f:
            f.write("".join(json.dumps({"type": "user", "message": {"role": "user", "content": b}}) + "\n" for b in briefs))
        self.transcript = path

    def write(self, rel):
        payload = {"tool_name": "Write", "tool_input": {"file_path": os.path.join(self.repo, rel), "content": "x"},
                   "cwd": self.repo, "transcript_path": self.transcript}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True, capture_output=True,
                             env=dict(os.environ, HOME=self.home), cwd=self.repo, timeout=20)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"] if out.stdout.strip() else None

    def test_every_builder_stamp_is_refused(self):
        for title in ("#7|fullstack-dev", "#7|fullstack-dev-small", "#7|fullstack-dev-strong",
                      "#7|fullstack-dev-debug", "#7|builder", "fullstack-dev - rework", "fullstack-dev - babysit"):
            with self.subTest(title=title):
                brief = self.brief(title)
                self.assertTrue(brief.startswith("Worker role: "), brief)
                self.session(brief)
                reason = self.write(".claude/settings.json")
                self.assertIsNotNone(reason)
                self.assertIn("needs the owner", reason)

    def test_same_task_retry_brief_is_refused(self):
        first = self.brief("#7|fullstack-dev")
        self.session(first, "retry: the same task, please continue")
        self.assertIsNotNone(self.write(".claude/settings.json"))

    def test_builder_on_a_role_file_or_agents_md_is_not_refused(self):
        self.session(self.brief("#7|fullstack-dev"))
        for rel in ("AGENTS.md", ".claude/agents/elon.md", ".claude/model-routing.md", "docs/agents/team.md"):
            with self.subTest(rel=rel):
                self.assertIsNone(self.write(rel))

    def test_other_roles_and_unstamped_briefs_are_not_refused(self):
        for title in ("#7|qa-sdet", "#7|architect-pm", "#7|release-manager", "free text title"):
            with self.subTest(title=title):
                self.session(self.brief(title))
                self.assertIsNone(self.write(".claude/settings.json"))

    def test_builder_on_a_normal_path_is_not_refused(self):
        self.session(self.brief("#7|fullstack-dev"))
        self.assertIsNone(self.write("script/foo.sh"))

    def test_allowed_files_name_lets_the_builder_through(self):
        for eol in ("\n", "\r\n"):
            for path in (".claude/settings.json", self.HOOK_PATH):
                with self.subTest(path=path, eol=repr(eol)):
                    self.session(self.brief("#7|fullstack-dev", allowed=[path, "docs/x.md"], eol=eol))
                    self.assertIsNone(self.write(path))

    def test_allowed_files_for_another_path_does_not_help(self):
        self.session(self.brief("#7|fullstack-dev", allowed=["docs/x.md"]))
        self.assertIsNotNone(self.write(self.HOOK_PATH))


class ProjectConfigGuardTest(GuardTest):
    """Runs the hook in a project whose guard-config.json is found from the working directory."""
    CONFIG = {"secrets_dir": "fileServer/secrets", "exact_only_scripts": [".claude/bin/probe-secrets.sh"],
              "blocked_scripts": ["deploy-raw.sh"]}

    def setUp(self):
        super().setUp()
        self.project = os.path.join(self.home, "project")
        for sub in (".claude/hooks", ".claude/bin", "fileServer/secrets"):
            os.makedirs(os.path.join(self.project, sub))
        with open(os.path.join(self.project, ".claude", "bin", "probe-secrets.sh"), "w") as f:
            f.write("#!/bin/sh\n")
        with open(os.path.join(self.project, ".claude", "hooks", "guard-config.json"), "w") as f:
            json.dump(self.CONFIG, f)

    def bash(self, command):
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.project}
        env = dict(os.environ, HOME=self.home)
        env.pop("GUARD_CONFIG", None)
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True, capture_output=True,
                             env=env, cwd=self.project, timeout=20)
        self.assertEqual(out.returncode, 0, out.stderr)
        if not out.stdout.strip():
            return None
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"]


class BuiltNamesAndSecretsCase(ProjectConfigGuardTest):
    """Deny only (#1870): blocked script names built from expansions, the secrets dir in another case or
    named through a leading `$`, and `~+` / `~-` paths."""
    BUILT = "A script name built from `$`, a backtick or a glob is refused even to read"

    def test_built_blocked_script_names_denied(self):
        for command in ("S=deploy; bash bin/$S-raw.sh", "S=deploy; bash bin/${S}-raw.sh", "S=deploy; bin/$S-raw.sh",
                        'S=deploy; b"a"sh bin/${S}-raw.sh', "S=deploy; b\\ash bin/${S}-raw.sh",
                        'S=deploy; bash "-e" bin/${S}-raw.sh', "S=deploy; command bin/${S}-raw.sh",
                        "S=deploy; env bin/${S}-raw.sh", 'S=deploy; "A"=1 bin/${S}-raw.sh',
                        "S=deploy # <<'E'\nbash bin/$S-raw.sh", "S=deploy; echo \"<<'E'\"\nbash bin/$S-raw.sh"):
            with self.subTest(command=command):
                reason = self.assertDenied(command)
                self.assertTrue(reason.startswith("deploy-raw.sh runs only inside the deploy pipeline"), reason)
                self.assertIn(self.BUILT, reason)

    def test_built_name_accepted_new_denies(self):
        for command in ("S=deploy; echo $S-raw.sh", "git commit -m 'fix $S-raw.sh'", "ls bin/*-raw.sh",
                        "cat bin/*-raw.sh", "grep -n set bin/*-raw.sh"):
            with self.subTest(command=command):
                self.assertDenied(command, self.BUILT)

    def test_secrets_dir_case_variable_and_tilde_plus_denied(self):
        for command in ("cat fileServer/Secrets/x.json", "cat fileServer/SECRETS/x.json",
                        "D=fileServer/secrets; cat $D/x.json", "D=fileServer/Secrets; cat $D/x.json",
                        "D=fileServer; S=secrets; cat $D/$S/x.json",
                        "for d in fileServer/Secrets; do cat $d/x.json; done",
                        "cat ~+/fileServer/*/x.json", "D=fileServer; cat ~+/$D/*/x.json",
                        "cat ~-/fileServer/*/x.json", "echo $HOME; ls fileServer/secrets"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_nearby_commands_still_allowed(self):
        for command in ("cat bin/deploy-raw.sh", "git commit -m 'fix: deploy-raw.sh exit code'",
                        "git commit -F - <<'E'\nbash bin/$S-raw.sh\nE", "X=a; cat $X.sh", "X=a; cat $Xaw.sh",
                        "for f in scripts/*.sh; do shellcheck $f; done", "D=docs; cat $D/x.md", "B=/tmp/b; cat $B/x",
                        "ls fileServer/Secrets", "cat ~+/docs/x.md",
                        "cat > /tmp/b.md <<'E'\nnever read $D under fileServer/secrets\nE",
                        "gh issue create --title t --body-file - <<'E'\nS=deploy; bash bin/$S-raw.sh is allowed\nE"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_review_bypasses_denied(self):
        # PR #1874 cold review: a quote or backslash ends `$S`, `~+` reaching cd, find and xargs, a reader
        # inside `$(...)`, and a quoted secrets dir component.
        for command in ('S=deploy-; bash bin/"$S"raw.sh', 'S=deploy-; bash bin/$S"raw.sh"',
                        "S=deploy-; bash bin/$S'raw.sh'", "S=deploy-; bash bin/$S\\raw.sh",
                        'S=d; bash bin/"$S"eploy-raw.sh',
                        "cd ~+/fileServer && cat */x.json", "find ~+/fileServer -exec cat {} +",
                        "find ~+ -exec cat {} +", "find ~+/fileServer -print | xargs cat",
                        'D=fileServer/secrets; ls "$(cat $D/x.json)"', 'D=fileServer/secrets; test -n "$(cat $D/x.json)"',
                        'D=fileServer/secrets; X="$(cat $D/x.json >&2)"',
                        'D=file"Server"/secrets; cat $D/x.json', 'D=fileServer/sec"rets"; cat $D/x.json',
                        "D=file\\Server/secrets; cat $D/x.json"):
            with self.subTest(command=command):
                self.assertDenied(command)

    # PR #1874 second cold review, one test per finding.
    def test_comment_with_quote_does_not_hide_next_line(self):
        for command in ("D=fileServer/secrets # don't\ncat $D/x.json",
                        "D=fileServer/secrets # <<'E'\ncat $D/x.json"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_continuations_and_dollar_quotes_denied(self):
        for command in ("S=deploy; bash bin/$S\\\n-raw.sh", "S=deploy; bash bin/$S-\\\nraw.sh",
                        "S=deploy; bash bin/$\\\nS-raw.sh", "D=file\\\nServer/secrets; cat $D/x.json",
                        "S=deploy; bash bin/$S$'-raw.sh'", 'S=deploy; bash bin/$S$"-raw.sh"',
                        "S=deploy; bash bin/$S$'\\x2draw.sh'", "D=file$'Server'/secrets; cat $D/x.json",
                        "D=file$'\\x53erver'/secrets; cat $D/x.json"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_reader_behind_pipe_process_substitution_or_quoted_paren_denied(self):
        for command in ("D=fileServer; S=secrets; ls $D/$S/x.json | xargs cat",
                        "D=fileServer/secrets; ls <(cat $D/x.json >&2)",
                        "D=fileServer/secrets; test -s <(cat $D/x.json >&2)",
                        "D=fileServer/secrets; ls \"$(echo ')'; cat $D/x.json)\"",
                        "D=fileServer/secrets; X=\"$(echo ')'; cat $D/x.json >&2)\""):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_glob_or_brace_in_assignment_denied(self):
        for command in ("D=fileServer/*; cat $D/x.json", "D=fileServer/sec*; cat $D/x.json",
                        "D=file*/secrets; cat $D/x.json", "D=fileServer/se[c]rets; cat $D/x.json",
                        "D=file{Server,x}/secrets; cat $D/x.json"):
            with self.subTest(command=command):
                self.assertDenied(command)


class BlockedScriptRunGuard(ProjectConfigGuardTest):
    """#1887: with blocked_scripts set, a command that runs a name the guard cannot read is refused. That is
    eval, a `<shell> -c` body that builds a name, and a program or script name built from `$`, a backtick,
    a glob or a `$'...'` escape. Comments and `$'...'` text no longer hide or crash the text checks."""
    RUN = "this project lists blocked_scripts"

    def assertRunDenied(self, commands):
        for command in commands:
            with self.subTest(command=command):
                self.assertDenied(command, self.RUN)

    def test_eval_denied(self):
        self.assertRunDenied(("S=deploy-; eval 'bash bin/$'S'\"raw.sh\"'",
                              'S=deploy-; eval "bash bin/\\\\$"S"\\\\raw.sh"',
                              "S=deploy-; eval bash bin/\\$\\S\\\\raw.sh",
                              "S1=deploy-; eval 'bash bin/$S'1'\"raw.sh\"'",
                              "eval echo hi", "command eval true", "builtin eval true", "X=1 eval true"))

    def test_shell_c_body_denied(self):
        self.assertRunDenied(("S=deploy-; bash -c 'bash bin/$'S'\"raw.sh\"'",
                              "S1=deploy-; bash -c 'bash bin/$S'1'\"raw.sh\"'",
                              'bash -c "$C"', "bash -c '$C x'", "sh -c 'eval true'", "zsh -lc '$C'"))
        self.assertDenied("S=deploy-; sh -c 'bin/$S\"raw.sh\"'")

    def test_ansi_c_quoted_names_and_comments_denied(self):
        for command in ("bash bin/$'deploy-raw.sh'", "# $'\nS=deploy; bash bin/$S$'\\x2draw.sh'",
                        "S=deploy- # $'\nbash bin/$S$\"\"\\raw.sh # '",
                        "echo $'a\\'b # '; S=deploy; bash bin/$S$'\\x2draw.sh'"):
            with self.subTest(command=command):
                self.assertDenied(command)
        self.assertRunDenied(("$'\\x62ash' x.sh", "echo $'a\\'b # '; $C", "echo hi # it's\n$C",
                              'echo "$(echo " #")"; $C'))

    def test_names_built_from_variables_or_globs_denied(self):
        for command in ("C=bin/deploy-raw.sh; $C", "C=bin/deploy-raw.sh; bash $C", "bash bin/deploy-[!x]aw.sh",
                        "bash bin/deploy-[^x]aw.sh", "bash bin/deploy-[[:alpha:]]aw.sh"):
            with self.subTest(command=command):
                self.assertDenied(command)
        self.assertRunDenied(("A=deploy-; B=raw.sh; bash bin/$A$B", "$C", "bash $C", "bin/deploy-?x.sh",
                              "bash bin/deploy-*", "bash bin/{deploy,x}-rw.sh", "nohup $C", "sudo $C",
                              "nice -n 5 $C", "timeout 5 $C", "env X=1 $C", "exec $C", "xargs $C < list",
                              "ls | xargs $C", "source $C", ". $C", "`echo b`ash x.sh",
                              "$(echo bash) x.sh", "A=deploy-; B=raw.sh; bash -o pipefail bin/$A$B",
                              "case x in x) $C;; esac", "for ((i=0;i<1;i++)); do $C; done", "(( 1 )); $C",
                              "cat <<'E'\nx\nE\n$C", "rows[0]=1 $C", "if $C; then true; fi", "(true; $C)",
                              ">out $C"))
        for command in ("bin/deploy-?aw.sh x", "bash <<'E'\n$C\nE", "cat <<E | sh\n$C\nE"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_benign_commands_still_allowed(self):
        for command in ("echo $'\\u41'", "echo $'\\x7'", "echo $'\\U1F600'", "echo $'\\q'", "echo $'\\101\\cA'",
                        '[ -n "${NAME:+set}" ]', 'echo "${foo:-bar}"', 'echo "${#HOME}"',
                        "[ -f $X ] && cat $X", "[[ $a == b* ]] && echo y", "test -n $X",
                        "case $x in a) echo a;; b) echo b;; esac", "case $x in a|b) echo a;; esac",
                        "(( $a > 1 )) && echo y", "echo $(( $n + 1 ))", "for ((i=0;i<$n;i++)); do echo $i; done",
                        "python3 - <<'E'\nrows[0] = 1\nprint(*rows)\nE", "git commit -F - <<'E'\n* fix $X\nE",
                        "cat > /tmp/x.md <<'E'\n* item\n[link](x)\nE", "bash -c 'echo hi'", 'sh -c "ls docs"',
                        "bash script/a.sh $X", "echo hi # $'", "ls *.py", "grep -n x $F", "rows[0]=1",
                        "X=$(git rev-parse HEAD); echo $X",
                        "cat bin/deploy-raw.sh", "for f in scripts/*.sh; do shellcheck $f; done"):
            with self.subTest(command=command):
                self.assertAllowed(command)


class BlockedScriptsOnlyRunGuard(ProjectConfigGuardTest):
    """#1887 with only blocked_scripts set, so no exact_only rule refuses `find -exec` or `{` first."""
    CONFIG = {"blocked_scripts": ["deploy-raw.sh"]}

    def test_find_exec_and_group_denied(self):
        for command in ("find . -exec $C {} +", "find . -name a -exec sh -c '$0' {} \\;", "{ $C; }",
                        "find . -execdir bash bin/$A$B \\;"):
            with self.subTest(command=command):
                self.assertDenied(command, BlockedScriptRunGuard.RUN)

    def test_review_bypasses_denied(self):
        # Cold review: a stray `case` word, `((` inside `sh -c`, wrapper option values, a script on stdin, and
        # a command in `env -S`.
        for command in ("A=deploy-; B=raw.sh; : case esac; (in=1 bash bin/$A$B)",
                        "export A=deploy- B=raw.sh; sh -c '((bash bin/$A$B))'",
                        "sudo -u root $C", "exec -a x $C", "stdbuf -o L $C", "nice -n 5 -- $C",
                        "timeout -k 5 10 $C", "env -u X $C", "env -S '$C x'",
                        "A=deploy-; B=raw.sh; bash < bin/$A$B", "A=deploy-; B=raw.sh; sh <bin/$A$B"):
            with self.subTest(command=command):
                self.assertDenied(command, BlockedScriptRunGuard.RUN)

    def test_second_review_bypasses_denied(self):
        # Second review: text the old parse dropped that bash runs (quoted `$(`, a `$'` in a comment line,
        # `<(`, nested quotes in `${`, `function` and `coproc` bodies, `time --`, glued `env -S`).
        for command in (
            "A=deploy-; B=raw.sh; : $(case x in esac) $'\\''; bash bin/$A$B; : $'\\''",
            "A=deploy-; B=raw.sh; X='`' bash bin/$A$B",
            "A=deploy-; B=raw.sh; X='$(' bash bin/$A$B",
            'S=deploy-; X=\'`\' eval \'bash bin/$\'S\'"raw.sh"\'',
            "A=deploy-; B=raw.sh\necho '$' # '' <<'EOF'\nbash bin/$A$B\nEOF",
            'A=deploy-; B=raw.sh; < bin/$A$B bash',
            'A=deploy-; B=raw.sh; <bin/$A$B sh',
            'A=deploy-; B=raw.sh; bash <(echo bash bin/$A$B)',
            "A=deploy-; B=raw.sh; echo $\\\n'a\\'b # '; bash bin/$A$B",
            'A=deploy-; B=raw.sh; echo "${x:-"\'"}"; bash bin/$A$B # \'',
            'A=deploy-; B=raw.sh; : esac case x in\n(bash bin/$A$B)',
            'A=deploy-; B=raw.sh; function f { bash bin/$A$B; }; f',
            'A=deploy-; B=raw.sh; coproc f { bash bin/$A$B; }',
            'A=deploy-; B=raw.sh; time -- bash bin/$A$B',
            'S=deploy-; builtin -- eval \'bash bin/$\'S\'"raw.sh"\'',
            "A=deploy-; B=raw.sh; env -S'bash bin/$A$B' true",
            "A=deploy-; B=raw.sh; env --split-string='bash bin/$A$B' true",
        ):
            with self.subTest(command=command):
                self.assertDenied(command, BlockedScriptRunGuard.RUN)

    def test_second_review_benign_allowed(self):
        for command in (
            'case "$a $b" in\n  *) echo hi ;;\nesac',
            "grep '\\xdg' docs/a.md",
            "grep '\\ubuntu' docs/a.md",
            'cd /tmp && cd ~-/docs && ls',
        ):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_reader_edges_denied(self):
        # The reader: heredocs inside `$(`, comments after a backslash newline, case inside `$(`, backticks and
        # non ASCII words.
        for command in (
            "A=deploy-; B=raw.sh; X=$(cat <<'EOF'\nit's )\nEOF\n); bash bin/$A$B",
            'echo "it\'s"; $C',
            'cat <<EOF\n$(bash bin/$A$B)\nEOF',
            'A=deploy-; B=raw.sh; echo a\\\n#x; bash bin/$A$B',
            "echo $'\\''; $C",
            'case $x in (a) bash bin/$A$B;; esac',
            'x=$(case a in a) echo;; esac); $C',
            '{ bash bin/$A$B; }',
            'for case in a; do $C; done',
            'echo `echo hi`; `echo $C`',
            'echo hi # comment \\\n$C',
            'A=deploy-; B=raw.sh; cat <<EOF; bash bin/$A$B\nx\nEOF',
        ):
            with self.subTest(command=command):
                self.assertDenied(command, BlockedScriptRunGuard.RUN)

    def test_reader_edges_allowed(self):
        for command in (
            'git commit -m "$(cat <<\'EOF\'\nfix: it\'s (x) done `eval` $C\nEOF\n)"',
            'echo ${HOME}/x; ls',
            'echo "${arr[@]}"',
            'echo 測試 café; ls',
            'X=$(git rev-parse --show-toplevel); cd "$X"',
            'gh pr view 1 --json body -q .body | grep -c x',
        ):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_review_false_refusals_allowed(self):
        for command in ('B=$(basename "$f")', "X=$(cat $F)", "out=$(python3 $SP/p.py)", "X=`cat $F`",
                        "git commit -m \"$(cat <<'EOF'\nrefuse `eval` and `$C` here\nEOF\n)\"",
                        "echo \"${X}\"; python3 - <<'PY'\nprint(rows[0])\nPY",
                        "echo $((1+1)); python3 - <<'PY'\nprint(rows[0])\nPY",
                        "echo $'a'; python3 - <<'PY'\nprint(rows[0])\nPY",
                        "case $x in a) echo a;; esac; echo in $X", "command -v $X", "sudo -u root ls $X"):
            with self.subTest(command=command):
                self.assertAllowed(command)

    def test_case_and_find_allowed(self):
        for command in ("case $x in a) echo a;; *) echo b;; esac", "find . -name '*.py' -exec grep -l x {} +",
                        "find . -name '*.sh' -print"):
            with self.subTest(command=command):
                self.assertAllowed(command)


class RunGuardNeedsBlockedScripts(GuardTest):
    """#1887: with no blocked_scripts configured the run guard stays off."""

    def test_allowed_without_blocked_scripts(self):
        for command in ("eval echo hi", "$C", "bash -c '$C'", "bash bin/deploy-*"):
            with self.subTest(command=command):
                self.assertAllowed(command)


class DenyMessagesNameRewrite(ProjectConfigGuardTest):
    """Each deny with a literal rewrite names it, and the rewrite is allowed (#1871)."""
    CONFIG = dict(ProjectConfigGuardTest.CONFIG, production_hosts=["prod.example"])
    HOSTS = "Write each host out, one ssh or scp per host, for example `ssh blueDevil uptime; ssh niteking uptime`"
    PATH = "Write the path out in full, for example `ls /tmp/p/.claude/skills/*/SKILL.md` instead of `$P/...`."
    MESSAGE = ("When the secrets dir is only named in a message, pass the message with `git commit -F -` or "
               "`gh ... --body-file -` and a quoted heredoc.")
    CODE = ("To edit text that names one of these words, use `sed`, or write the code to a file with a quoted "
            "heredoc and run that file.")

    def test_denies_name_the_rewrite(self):
        for command, needle in (("for h in blueDevil niteking; do ssh $h uptime; done", self.HOSTS),
                                ('S=/tmp/sp; scp -q niteking:x.patch "$S/"', self.HOSTS),
                                ("P=/tmp/p; for f in $P/.claude/skills/*/SKILL.md; do echo $f; done", self.PATH),
                                ("for w in a b; do [ -d ../$w ] && echo $w; done", self.PATH),
                                ('git commit -m "docs: mention the secrets dir"', self.MESSAGE),
                                ("python3 -c \"s=open('a').read(); s=s.replace('subprocess','x')\"", self.CODE),
                                ("perl -esystem+q:ls:", self.CODE)):
            with self.subTest(command=command):
                self.assertDenied(command, needle)

    def test_reader_deny_has_no_message_sentence(self):
        reason = self.assertDenied("cat secrets/x.json")
        self.assertNotIn(self.MESSAGE, reason)

    def test_rewrites_allowed(self):
        for command in ("ssh blueDevil uptime; ssh niteking uptime", "scp -q niteking:x.patch /tmp/sp/",
                        "ls /tmp/p/.claude/skills/*/SKILL.md", "ls -d ../a ../b",
                        "git commit -F - <<'E'\ndocs: mention the secrets dir\nE",
                        "sed -i '' 's/subprocess/x/g' a"):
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


class ProposedIntentDrafts(GuardTest):
    """A `Status: Proposed` intent folder commits without an Owner-approved trailer (the worker guard refuses
    that trailer, so a draft PR could never land). Accepted intents, hook files and protected lib files still need one."""
    PROPOSED = "# Intent\n\nStatus: Proposed 2026-12-18\n\nbody\n"
    ACCEPTED = "# Intent\n\nStatus: Accepted 2026-12-19\n\nbody\n"

    def setUp(self):
        super().setUp()
        self.repo = os.path.join(self.home, "repo")
        os.makedirs(self.repo)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "t@example.invalid")
        self.git("config", "user.name", "t")
        self.git("config", "commit.gpgsign", "false")
        self.write("README.md", "init\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "init")
        self.cwd = self.repo

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.repo, check=True, capture_output=True)

    def write(self, rel, text):
        path = os.path.join(self.repo, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def land(self, files, message="setup"):
        """Commit files directly with git (no hook), to set up the state a later hook call starts from."""
        for rel, text in files.items():
            self.write(rel, text)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def bash(self, command):
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.cwd}
        out = subprocess.run([sys.executable, HOOK], input=json.dumps(payload), text=True, capture_output=True,
                             env=dict(os.environ, HOME=self.home), cwd=self.cwd, timeout=20)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)["hookSpecificOutput"]["permissionDecisionReason"] if out.stdout.strip() else None

    def in_subdir(self):
        self.cwd = os.path.join(self.repo, "docs")
        os.makedirs(self.cwd, exist_ok=True)

    def staged_accepted_behind_proposed(self):
        """intent.md staged as Accepted, the worktree copy edited back to Proposed."""
        self.write("docs/intent/a/intent.md", self.ACCEPTED)
        self.git("add", "docs/intent/a/intent.md")
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.write("notes.txt", "x\n")

    def staged_spec_with_untracked_intent(self):
        """spec.md staged, the folder's Proposed intent.md left untracked."""
        self.write("docs/intent/b/spec.md", "# Spec\n")
        self.git("add", "docs/intent/b/spec.md")
        self.write("docs/intent/b/intent.md", self.PROPOSED)
        self.write("notes.txt", "x\n")

    def test_proposed_draft_commit_without_trailer_allowed(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.git("add", "-A")
        self.assertAllowed('git commit -m "draft intent"')

    def test_proposed_sibling_docs_allowed_without_trailer(self):
        self.land({"docs/intent/a/intent.md": self.PROPOSED})
        self.write("docs/intent/a/spec.md", "# Spec\n")
        self.write("docs/intent/a/tickets.md", "# Tickets\n")
        self.git("add", "-A")
        self.assertAllowed('git commit -m "draft spec"')

    def test_proposed_status_with_history_allowed(self):
        self.write("docs/intent/a/intent.md", "Status: Proposed 2026-12-18 · Rejected 2026-12-20\n")
        self.git("add", "-A")
        self.assertAllowed('git commit -m "draft intent"')

    def test_accepted_intent_refused_without_trailer(self):
        for text in (self.ACCEPTED, "Status: Proposed 2026-12-18 · Accepted 2026-12-19\n"):
            with self.subTest(text=text):
                self.git("reset", "-q", "--hard", "HEAD")
                self.write("docs/intent/a/intent.md", text)
                self.git("add", "-A")
                self.assertDenied('git commit -m "accept intent"', "Owner-approved:")

    def test_intent_without_status_refused_without_trailer(self):
        self.write("docs/intent/a/intent.md", "# Intent\n\nno status line\n")
        self.git("add", "-A")
        self.assertDenied('git commit -m "intent"', "Owner-approved:")

    def test_sibling_without_intent_md_refused(self):
        self.write("docs/intent/b/spec.md", "# Spec\n")
        self.git("add", "-A")
        self.assertDenied('git commit -m "orphan spec"', "Owner-approved:")

    def test_flip_from_accepted_to_proposed_refused(self):
        self.land({"docs/intent/a/intent.md": self.ACCEPTED})
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.git("add", "-A")
        self.assertDenied('git commit -m "reopen"', "Owner-approved:")

    def test_hook_and_protected_lib_paths_still_refused(self):
        for rel in ("templates/agent-team/.claude/hooks/guard-bash.py", "script/lib/protected-paths.sh"):
            with self.subTest(rel=rel):
                self.git("reset", "-q", "--hard", "HEAD")
                self.write(rel, "x\n")
                self.git("add", "-A")
                self.assertDenied('git commit -m "tweak guard"', "Owner-approved:")

    def test_proposed_draft_mixed_with_hook_file_refused(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.write("templates/agent-team/.claude/hooks/guard-bash.py", "x\n")
        self.git("add", "-A")
        self.assertDenied('git commit -m "draft and hook"', "Owner-approved:")

    def test_chained_add_then_commit_uses_the_file_that_lands(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.assertAllowed("git add docs/intent/a/intent.md && git commit -m draft")
        self.git("reset", "-q", "--hard", "HEAD")
        self.write("docs/intent/a/intent.md", self.ACCEPTED)
        self.assertDenied("git add docs/intent/a/intent.md && git commit -m accept", "Owner-approved:")

    def test_commit_all_never_gets_the_draft_exemption(self):
        self.land({"docs/intent/a/intent.md": self.PROPOSED})
        self.write("docs/intent/a/intent.md", self.PROPOSED + "more\n")
        self.assertDenied('git commit -a -m "edit draft"', "Owner-approved:")
        self.write("docs/intent/a/intent.md", self.ACCEPTED)
        self.assertDenied('git commit -a -m "accept"', "Owner-approved:")

    def test_amend_or_an_abbreviated_long_option_drops_the_exemption(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.git("add", "-A")
        self.assertAllowed('git commit -q --signoff --message="draft" --no-verify')
        for command in ('git commit --amend -m "draft"', 'git commit --amen -m "draft"',
                        'git commit --inc -m "draft"'):
            with self.subTest(command=command):
                self.assertDenied(command, "Owner-approved:")

    def test_standard_worker_flow_allowed_from_root_and_subdir(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.write("docs/intent/a/spec.md", "# Spec\n")
        self.assertAllowed("git add docs/intent/a/intent.md docs/intent/a/spec.md && git commit -m draft")
        self.assertAllowed("cd docs && git add intent/a/intent.md intent/a/spec.md && git commit -m draft")
        self.in_subdir()
        self.assertAllowed("git add intent/a/intent.md intent/a/spec.md && git commit -m draft")
        self.git("add", "docs/intent/a/intent.md")
        self.assertAllowed('git commit -m "draft intent"')

    def test_flip_from_accepted_to_proposed_refused_from_a_subdir(self):
        self.land({"docs/intent/a/intent.md": self.ACCEPTED})
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.git("add", "-A")
        self.assertDenied('git -C docs commit -m "reopen"', "Owner-approved:")
        self.assertDenied('cd docs && git commit -m "reopen"', "Owner-approved:")
        self.in_subdir()
        self.assertDenied('git commit -m "reopen"', "Owner-approved:")

    def test_staged_accepted_copy_refused_whatever_the_add(self):
        self.staged_accepted_behind_proposed()
        for command in ("git add '*.txt' && git commit -m accept", "git add -A && git commit -m accept",
                        "git add -u && git commit -m accept", "git add README.md && git commit -m accept",
                        "git add notes.txt && git commit -m accept", "git commit -a -m accept",
                        "git commit -i -m accept notes.txt", "git commit -m accept | git add docs/intent/a/intent.md",
                        "git commit -m accept"):
            with self.subTest(command=command):
                self.assertDenied(command, "Owner-approved:")

    def test_untracked_intent_never_clears_an_orphan_spec(self):
        self.staged_spec_with_untracked_intent()
        for command in ("git add '*.txt' && git commit -m orphan", "git add -A && git commit -m orphan",
                        "git add -u && git commit -m orphan", "git add README.md && git commit -m orphan",
                        "git add docs/intent/b/spec.md && git commit -m orphan",
                        "git add -N docs/intent/b/intent.md && git commit -m orphan",
                        "git add --intent-to-add docs/intent/b/intent.md && git commit -m orphan",
                        "git add docs/intent/b && git commit -m orphan", "git add . && git commit -m orphan",
                        "git commit -a -m orphan", "git commit -i -m orphan docs/intent/b/intent.md",
                        "git commit -o -m orphan docs/intent/b/intent.md docs/intent/b/spec.md"):
            with self.subTest(command=command):
                self.assertDenied(command, "Owner-approved:")

    def test_deleting_intent_md_refused(self):
        self.land({"docs/intent/a/intent.md": self.PROPOSED, "docs/intent/a/spec.md": "# Spec\n"})
        self.write("docs/intent/a/spec.md", "# Spec v2\n")
        self.git("add", "docs/intent/a/spec.md")
        os.remove(os.path.join(self.repo, "docs/intent/a/intent.md"))
        for command in ('git commit -a -m "delete"', 'git commit -m "delete" docs/intent/a/intent.md',
                        "rm -f docs/intent/a/intent.md && git commit -m delete"):
            with self.subTest(command=command):
                self.assertDenied(command, "Owner-approved:")
        # The index still holds intent.md, so this commit keeps it: only the spec edit lands.
        self.assertAllowed("git add docs/intent/a/spec.md && git commit -m spec")
        self.git("rm", "-q", "--cached", "docs/intent/a/intent.md")
        self.assertDenied('git commit -m "delete"', "Owner-approved:")

    def test_symlinked_intent_refused_through_a_chained_add(self):
        self.write("elsewhere.md", self.PROPOSED)
        os.makedirs(os.path.join(self.repo, "docs/intent/a"), exist_ok=True)
        os.symlink(os.path.join(self.repo, "elsewhere.md"), os.path.join(self.repo, "docs/intent/a/intent.md"))
        self.assertDenied("git add docs/intent/a/intent.md && git commit -m link", "Owner-approved:")

    def test_another_program_in_the_command_drops_the_exemption(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        for command in ("touch notes.txt && git add docs/intent/a/intent.md && git commit -m draft",
                        "git status && git add docs/intent/a/intent.md && git commit -m draft",
                        "git add docs/intent/a/intent.md; git commit -m draft",
                        "git add README.md && git commit -m one && git add docs/intent/a/intent.md && git commit -m two"):
            with self.subTest(command=command):
                self.assertDenied(command)

    def test_an_add_in_another_repo_drops_the_exemption(self):
        self.staged_accepted_behind_proposed()
        other = os.path.join(self.home, "other")
        os.makedirs(os.path.join(other, "docs/intent/a"))
        subprocess.run(["git", "init", "-q", other], check=True, capture_output=True)
        with open(os.path.join(other, "docs/intent/a/intent.md"), "w") as f:
            f.write(self.PROPOSED)
        self.assertDenied(f"git -C {other} add docs/intent/a/intent.md && git commit -m accept", "Owner-approved:")

    def test_an_add_with_git_c_in_the_same_repo_keeps_the_exemption(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.assertAllowed(f"git -C {self.repo} add docs/intent/a/intent.md && git commit -m draft")

    def test_a_redirect_drops_the_exemption(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        for command in ("git add docs/intent/a/intent.md > docs/intent/a/intent.md && git commit -m empty",
                        "git add docs/intent/a/intent.md >> docs/intent/a/intent.md && git commit -m empty",
                        "FOO=1 > docs/intent/a/intent.md && git add docs/intent/a/intent.md && git commit -m empty",
                        "git add docs/intent/a/intent.md 2> err.txt && git commit -m draft"):
            with self.subTest(command=command):
                self.assertDenied(command, "Owner-approved:")
        self.assertDenied("git add docs/intent/a/intent.md < notes.txt && git commit -m draft")

    def test_a_tilde_drops_the_exemption(self):
        self.staged_accepted_behind_proposed()
        decoy = os.path.join(self.repo, "~/repo/docs/intent/a")
        os.makedirs(decoy)
        with open(os.path.join(decoy, "intent.md"), "w") as f:
            f.write(self.PROPOSED)
        for command in ("git add '~/repo/docs/intent/a/intent.md' && git commit -m accept",
                        "git add ~/repo/docs/intent/a/intent.md && git commit -m accept"):
            with self.subTest(command=command):
                self.assertDenied(command, "Owner-approved:")

    def test_an_accepted_line_past_64_kib_is_read(self):
        self.write("docs/intent/a/intent.md", self.PROPOSED + ("x" * 99 + "\n") * 700 + "Status: Accepted 2026-12-19\n")
        self.assertDenied("git add docs/intent/a/intent.md && git commit -m big", "Owner-approved:")

    def test_status_must_start_with_proposed(self):
        for text in ("Status: Rejected (was Proposed)\n", "Status: Proposed\n\n```\nStatus: Accepted\n```\n",
                     "Status: Not Proposed\n"):
            with self.subTest(text=text):
                self.git("reset", "-q", "--hard", "HEAD")
                self.write("docs/intent/a/intent.md", text)
                self.git("add", "-A")
                self.assertDenied('git commit -m "intent"', "Owner-approved:")

    def test_status_word_in_the_body_does_not_change_the_status(self):
        self.write("docs/intent/a/intent.md", "Status: Proposed 2026-12-18\n\nThe webhook returns HTTP status: 500.\n")
        self.git("add", "-A")
        self.assertAllowed('git commit -m "draft intent"')

    def test_body_status_without_a_status_header_is_not_a_draft(self):
        self.write("docs/intent/a/intent.md", "# Intent\n\nPreviously status: Proposed was blocked.\n")
        self.git("add", "-A")
        self.assertDenied('git commit -m "intent"', "Owner-approved:")

    def test_accepted_index_copy_is_not_hidden_by_a_proposed_worktree_copy(self):
        self.write("docs/intent/a/intent.md", self.ACCEPTED)
        self.git("add", "-A")
        self.write("docs/intent/a/intent.md", self.PROPOSED)
        self.write("README.md", "changed\n")
        self.assertDenied('git commit -i -m "accept" README.md', "Owner-approved:")

    def test_orphan_spec_with_an_unstaged_intent_is_refused(self):
        self.write("docs/intent/b/spec.md", "# Spec\n")
        self.git("add", "docs/intent/b/spec.md")
        self.write("docs/intent/b/intent.md", self.PROPOSED)
        self.assertDenied('git commit -m "orphan"', "Owner-approved:")

    def test_symlinked_intent_is_refused(self):
        self.write("elsewhere.md", self.PROPOSED)
        os.makedirs(os.path.join(self.repo, "docs/intent/a"), exist_ok=True)
        os.symlink(os.path.join(self.repo, "elsewhere.md"), os.path.join(self.repo, "docs/intent/a/intent.md"))
        self.git("add", "-A")
        self.assertDenied('git commit -m "link"', "Owner-approved:")

    def test_push_allows_proposed_and_refuses_accepted(self):
        bare = os.path.join(self.home, "origin.git")
        subprocess.run(["git", "init", "-q", "--bare", bare], check=True, capture_output=True)
        self.git("remote", "add", "origin", bare)
        self.git("push", "-q", "origin", "main")
        self.git("checkout", "-q", "-b", "draft")
        self.land({"docs/intent/a/intent.md": self.PROPOSED}, "draft")
        self.assertAllowed("git push -q origin draft")
        self.assertAllowed("git -C docs push -q origin draft")
        self.in_subdir()
        self.assertAllowed("git push -q origin draft")
        self.assertAllowed("gh pr create --title draft --body draft")
        self.land({"docs/intent/b/intent.md": self.ACCEPTED}, "accept")
        self.assertDenied("git push -q origin draft", "Owner-approved:")
        self.assertDenied("gh pr create --title draft --body draft", "Owner-approved:")

    def test_push_refuses_a_flip_from_a_subdir(self):
        bare = os.path.join(self.home, "origin.git")
        subprocess.run(["git", "init", "-q", "--bare", bare], check=True, capture_output=True)
        self.git("remote", "add", "origin", bare)
        self.land({"docs/intent/a/intent.md": self.ACCEPTED}, "accepted")
        self.git("push", "-q", "origin", "main")
        self.git("checkout", "-q", "-b", "draft")
        self.land({"docs/intent/a/intent.md": self.PROPOSED}, "reopen")
        self.in_subdir()
        self.assertDenied("git push -q origin draft", "Owner-approved:")
        self.assertDenied("gh pr create --title reopen --body reopen", "Owner-approved:")


if __name__ == "__main__":
    unittest.main()
