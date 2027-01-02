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
            "cat > ~/.cache/agent-team/tmp/report.md <<'EOF'\n"
            "bun test x\n"
            "`bun test y`\n"
            "$(bun test z)\n"
            "EOF"
        )

    def test_standalone_double_quoted_heredoc_delimiter(self):
        self.assertAllowed(
            "cat > ~/.cache/agent-team/tmp/report.md <<\"EOF\"\n"
            "bun test x\n"
            "EOF"
        )

    def test_tab_stripped_heredoc_delimiter(self):
        self.assertAllowed(
            "cat > ~/.cache/agent-team/tmp/report.md <<-'EOF'\n"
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
            "cat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n"
            "literal line\n"
            "EOF\n"
            "bunx playwright test",
            self.HEAVY,
        )

    def test_missing_terminator_conservative_denied(self):
        self.assertDenied(
            "cat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n"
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
            "cat > ~/.cache/agent-team/tmp/r.md <<EOF\n"
            "bunx playwright test\n"
            "EOF",
            self.HEAVY,
        )

    def test_bash_c_with_quoted_heredoc_literal_allowed(self):
        self.assertAllowed("bash -c \"cat <<'EOF'\\nbun test x\\nEOF\"")


class ShellScriptBoundary(GuardTest):
    """Command strings are JSON data only; the hook never executes them."""

    def test_outer_double_quoted_multiline_report_does_not_hide_expansion(self):
        self.assertDenied("bash -c \"\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n\"", "heavy-gate")

    def test_outer_double_quoted_report_backticks_denied(self):
        self.assertDenied("bash -c \"\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n`bunx playwright test`\nEOF\n\"", "heavy-gate")

    def test_report_header_inside_substitution_does_not_hide_heavy_job(self):
        self.assertDenied("echo $(\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\nbunx playwright test\nEOF\n)", "heavy-gate")

    def test_report_header_after_line_continuation_is_not_standalone(self):
        self.assertDenied("echo \\\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF", "heavy-gate")

    def test_leading_blank_lines_keep_standalone_report_literal(self):
        self.assertAllowed("\n  \ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bun test x)\nEOF")

    def test_consecutive_leading_reports_keep_literal_bodies(self):
        self.assertAllowed("cat > ~/.cache/agent-team/tmp/a.md <<'ONE'\n$(bun test x)\nONE\ncat > ~/.cache/agent-team/tmp/b.md <<'TWO'\n`bun test x`\nTWO")

    def test_report_after_plain_command_keeps_literal_body(self):
        self.assertAllowed("echo ready\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF")

    def test_unclosed_text_sink_heredoc_after_another_command_is_checked(self):
        self.assertDenied("mkdir -p ~/.cache/agent-team/tmp/out\ncat > ~/.cache/agent-team/tmp/out/r.md <<'EOF'\n$(bunx playwright test)", "heavy-gate")

    def test_apostrophe_in_earlier_comment_or_heredoc_body_keeps_brief_literal(self):
        self.assertAllowed("# owner's note\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF")
        self.assertAllowed("python3 - <<'PY'\n# it's (\nprint(1)\nPY\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF")

    def test_comment_paren_or_case_label_in_substitution_does_not_close_it(self):
        self.assertDenied("echo $(\n# )\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n)", "heavy-gate")
        self.assertDenied("echo $(case x in a) ;; esac\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n)",
                          "heavy-gate")

    def test_quoted_paren_inside_substitution_does_not_close_it(self):
        self.assertDenied("echo \"$(echo \"${x:-\")\" #}\")\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n\"",
                          "heavy-gate")
        self.assertDenied("echo $(echo $'\\')' # '\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF\n)",
                          "heavy-gate")

    def test_non_ascii_text_on_a_shell_line(self):
        self.assertDenied("echo 測試 && bunx playwright test", "heavy-gate")
        self.assertAllowed("echo 測試\ncat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF")

    def test_exception_in_the_strip_path_returns_the_unstripped_command(self):
        spec = importlib.util.spec_from_file_location("guard_bash_strip_inject", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        command = "cat > ~/.cache/agent-team/tmp/r.md <<'EOF'\n$(bunx playwright test)\nEOF"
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
            'bash -c \'cat > ~/.cache/agent-team/tmp/r.md <<\'"\'"\'EOF\'"\'"\'\nbunx playwright test\nEOF\'',
            "heavy-gate")

    def test_deeply_nested_shell_script_cannot_skip_guard(self):
        self.assertDenied('sh -c \'sh -c \'"\'"\'sh -c \'"\'"\'"\'"\'"\'"\'"\'"\'sh -c \'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'sh -c \'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'echo "$(bunx playwright test)"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'"\'\'"\'"\'"\'"\'"\'"\'"\'"\'\'"\'"\'\'')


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
        for command in (f"cd ~/.cache/agent-team/tmp; cat > ~/.cache/agent-team/tmp/m.md <<'E'\n{self.APPROVE_BODY}\nE",
                        f"X=1; cat > ~/.cache/agent-team/tmp/m.md <<'E'\n{self.APPROVE_BODY}\nE",
                        f"cd ~/.cache/agent-team/tmp; cat > brief.md <<'EOF'\n{self.PROMOTE_BODY}\nEOF",
                        "X=1; cat > ~/.cache/agent-team/tmp/b.md <<'E'\nnever read $D under fileServer/secrets\nE"):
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
        for title in ("#7|qa-sdet", "free text title"):
            with self.subTest(title=title):
                self.session(self.brief(title))
                self.assertIsNone(self.write(".claude/settings.json"))
        # R5: architect-pm cannot edit code/config files; release-manager in role:ops mode can edit Allowed files.
        self.session(self.brief("#7|architect-pm"))
        self.assertIn("architect-pm", self.write(".claude/settings.json") or "")
        self.session(self.brief("#7|release-manager", allowed=[".claude/settings.json"]))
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


class ElonApprovePromoteGuard(GuardTest):
    """#3613: opt-in `elon_can_approve_promote` allows coordinator-only `owner-approve.sh promote`."""
    SHA = "0123456789abcdef0123456789abcdef01234567"

    def setUp(self):
        super().setUp()
        self.approval_dir = os.path.join(self.home, ".config", "sample")
        os.makedirs(self.approval_dir)
        self.approval = os.path.join(self.approval_dir, "approval.json")
        self.cfg_path = os.path.join(self.home, "guard-config.json")
        self.extra_env = {"GUARD_CONFIG": self.cfg_path, "ORCA_DISPATCH_ID": "", "WORKER_ROLE": ""}
        self.set_config({"approval_namespace": "sample", "elon_can_approve_promote": True})
        self.set_brief("/elon\n")

    def set_config(self, cfg):
        with open(self.cfg_path, "w") as f:
            json.dump(cfg, f)

    def set_brief(self, text):
        path = os.path.join(self.home, "transcript.jsonl")
        with open(path, "w") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
        self.transcript = path

    def test_coordinator_opt_in_promote_allowed(self):
        self.assertAllowed(f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA}")
        self.assertAllowed(f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA} --schema")
        self.assertAllowed(f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA} --schema --apply")
        self.set_config({
            "approval_namespace": "sample",
            "production_branches": {"web/production": "web"},
            "elon_can_approve_promote": True,
        })
        self.assertAllowed(f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote web {self.SHA} --schema --apply")

    def test_default_off_and_non_boolean_denied(self):
        cmd = f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA}"
        for val in (None, False, "true", 1):
            with self.subTest(val=val):
                cfg = {"approval_namespace": "sample"}
                if val is not None:
                    cfg["elon_can_approve_promote"] = val
                self.set_config(cfg)
                self.assertDenied(cmd, "is the owner's own approval")

    def test_worker_sessions_and_high_risk_shapes_denied(self):
        cmd = f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA}"
        self.extra_env["ORCA_DISPATCH_ID"] = "ctx_999"
        self.assertDenied(cmd, "is the owner's own approval")
        self.extra_env["ORCA_DISPATCH_ID"] = ""

        self.extra_env["WORKER_ROLE"] = "release-manager"
        self.assertDenied(cmd, "is the owner's own approval")
        self.extra_env["WORKER_ROLE"] = ""

        self.set_brief("Worker role: release-manager\nRefs #1\n")
        self.assertDenied(cmd, "is the owner's own approval")

        self.set_brief("/elon\n")
        for bad in (
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh rollback {self.SHA}",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh host",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh status",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA} --apply",
            "ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote HEAD",
            f"bash -c 'ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA}'",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA} | cat",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA} # owner's ok\nELON_OWNER_APPROVED=1 bin/owner-approve.sh rollback {self.SHA}",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA} # comment",
            f"ELON_OWNER_APPROVED=1 bin/owner-approve.sh promote {self.SHA}\nELON_OWNER_APPROVED=1 bin/owner-approve.sh host",
            f"echo '{{}}' > {self.approval}",
        ):
            with self.subTest(bad=bad):
                self.assertDenied(bad, "owner's")


class CommentLineSplitting(GuardTest):
    """#3621: unquoted # comments end at newline without swallowing the next line or hiding commands."""

    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location("guard_bash_segments_test", HOOK)
        cls.mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.mod)

    def test_segments_treats_unquoted_hash_comment_to_eol_as_comment(self):
        cases = (
            ("ls # don't\necho SECOND", ["ls # don't", "echo SECOND"]),
            ('ls # say "hi\necho SECOND', ['ls # say "hi', "echo SECOND"]),
            ("ls # don't\\\necho SECOND", ["ls # don't\\", "echo SECOND"]),
            ("ls # comment \\\necho SECOND", ["ls # comment \\", "echo SECOND"]),
            ("# don't\necho SECOND", ["# don't", "echo SECOND"]),
            ("echo ok; # don't\necho SECOND", ["echo ok", "# don't", "echo SECOND"]),
            ("ls # it's\nbin/owner-approve.sh host", ["ls # it's", "bin/owner-approve.sh host"]),
            (
                "echo \"$(for ((i=0; i < 1 << 2; i++)); do\n echo $i\ndone)\" # it's\nbin/owner-approve.sh host",
                ["echo \"$(for ((i=0; i < 1 << 2; i++)); do\n echo $i\ndone)\" # it's", "bin/owner-approve.sh host"],
            ),
            (
                "echo \"$(time -p ((1 << 2\n + 3)))\" # it's\npkill -f node",
                ["echo \"$(time -p ((1 << 2\n + 3)))\" # it's", "pkill -f node"],
            ),
        )
        for cmd, expected in cases:
            with self.subTest(cmd=cmd):
                self.assertEqual(self.mod.segments(cmd), expected)

    def test_hash_inside_quotes_or_words_stays_ordinary_text(self):
        cases = (
            ("echo 'a # b'\necho c", ["echo 'a # b'", "echo c"]),
            ("echo 'a # b'; echo c", ["echo 'a # b'", "echo c"]),
            ('echo "a # b"; echo c', ['echo "a # b"', "echo c"]),
            ("echo foo#bar; echo c", ["echo foo#bar", "echo c"]),
            ("echo $#; echo c", ["echo $#", "echo c"]),
            (r"echo \# not a comment; echo c", [r"echo \# not a comment", "echo c"]),
            (r"echo $'a\'b # '; echo c", [r"echo $'a\'b # '", "echo c"]),
        )
        for cmd, expected in cases:
            with self.subTest(cmd=cmd):
                self.assertEqual(self.mod.segments(cmd), expected)

    def test_unclosed_fallback_never_opens_quote_on_hash_comment(self):
        cases = (
            ("echo \"$(a[1 << 2\n]=1)\" # it's\npkill -f node", "pkill -f node"),
            ("echo $(a[1 << 2\n]=1) # it's\npkill -f node", "pkill -f node"),
            ("echo \"$(a[1 << 2\n]=1)\" # comment \\\npkill -f node", "pkill -f node"),
            ("echo \"$(cat <<'EOF'\n# it's\n)\" # it's\npkill -f node", "pkill -f node"),
        )
        for cmd, expected_seg in cases:
            with self.subTest(cmd=cmd):
                self.assertIn(expected_seg, self.mod.segments(cmd))
                self.assertDenied(cmd, "pkill")

    def test_comment_and_nested_shell_forms_cannot_hide_commands(self):
        cases = (
            ("ls # it's\nbin/owner-approve.sh host", "owner's"),
            ("ls # comment \\\nbin/owner-approve.sh host", "owner's"),
            ("ls # it's\npkill -f node", "pkill"),
            ('echo "$(echo "fix #12")"; pkill -f node', "pkill"),
            ('gh pr comment 5 --body "$(printf "fix #12")"; bin/owner-approve.sh host', "owner's"),
            ("echo ${x:- #}; pkill -f node", "pkill"),
            ('echo "${x:-"}"}"; pkill -f node', "pkill"),
            ('echo "${x:-it\'s}"; pkill -f node', "pkill"),
            (r"echo $'a\'b # '; pkill -f node", "pkill"),
            ("git commit -m \"$(cat <<'EOF'\nfix: don't break\nEOF\n)\"; pkill -f node", "pkill"),
            ("git commit -m \"$(cat <<'EOF'\nfix: don't break\nEOF\n)\"; bin/owner-approve.sh host", "owner's"),
            ("git commit -m \"$(cat <<'EOF'\nfix: handle case insensitive names\nEOF\n)\"; pkill -f node", "pkill"),
            ("git commit -m \"$(cat <<'EOF'\nfix(guard): handle \" odd quote\nEOF\n)\"; pkill -f node", "pkill"),
            ("git commit -m \"$(cat <<-'EOF'\n\tfix: don't break\n\tEOF\n)\"; pkill -f node", "pkill"),
            ('echo "$(grep -c case notes.txt)"; pkill -f node', "pkill"),
            ('echo "$(case x in a) echo "fix #12";; esac)"; pkill -f node', "pkill"),
            ('echo "$( (echo "fix #12") )"; pkill -f node', "pkill"),
            ('echo "$(( (1 + 2) ))"; pkill -f node', "pkill"),
            ("echo $((1 << 2\n  + 3)) # it's\npkill -f node", "pkill"),
            ("echo $(( (1 << 2)\n  + 3)) # it's\npkill -f node", "pkill"),
            ("echo $(( (1 + 2))) # it's\npkill -f node", "pkill"),
            ("echo $((echo a); (echo b)) # it's\npkill -f node", "pkill"),
            ('echo "$( ((1 << 2\n  + 3)) && echo ok )" # it\'s\npkill -f node', "pkill"),
            ('echo "$( ((echo a); echo b) )"; pkill -f node', "pkill"),
            ("echo \"$(for ((i=0; i < 1 << 2; i++)); do\n echo $i\ndone)\" # it's\npkill -f node", "pkill"),
            ("echo \"$(for ((i=0; i < 1 << 2\n; i++)); do echo $i; done)\" # it's\npkill -f node", "pkill"),
            ("echo $(for ((i=0; i < 1 << 2\n; i++)); do echo $i; done) # it's\npkill -f node", "pkill"),
            ("echo \"$(for((i=0; i < 1 << 2; i++)); do\n echo $i\ndone)\" # it's\npkill -f node", "pkill"),
            ("echo \"$(time -p ((1 << 2\n + 3)))\" # it's\npkill -f node", "pkill"),
            ("echo \"$(time -p((1 << 2\n + 3)))\" # it's\npkill -f node", "pkill"),
            ("echo \"$(time ((1 << 2\n + 3)))\" # it's\npkill -f node", "pkill"),
            ("echo \"$(! time -p ((1 << 2\n + 3)))\" # it's\npkill -f node", "pkill"),
            ("echo \"$(time -p for ((i=0; i < 1 << 2; i++)); do\n echo $i\ndone)\" # it's\npkill -f node", "pkill"),
            ('echo "$(time -p case x in a) echo hi;; esac)" # it\'s\npkill -f node', "pkill"),
            ('echo `echo "fix #12"`; pkill -f node', "pkill"),
            ('echo "`echo \\"fix #12\\"`"; pkill -f node', "pkill"),
            ("echo `echo hi # don't`; pkill -f node", "pkill"),
            ('echo "$(echo a # ) )"\n)"; pkill -f node', "pkill"),
            ('echo "$(echo "fix #12")" # it\'s fine\nbin/owner-approve.sh host', "owner's"),
            ('echo "$(case x in "esac") echo hi;; esac)"; pkill -f node', "pkill"),
            ('echo "$(for x in a case b; do echo $x; done)"; pkill -f node', "pkill"),
            ('echo "$(for case in a b; do echo $case; done)"; pkill -f node', "pkill"),
        )
        for cmd, needle in cases:
            with self.subTest(cmd=cmd):
                self.assertDenied(cmd, needle)

    def test_strip_comment_and_join_continuations_respect_nested_quotes_and_comments(self):
        self.assertEqual(self.mod.strip_comment('echo "$(echo "fix #12")"'), 'echo "$(echo "fix #12")"')
        self.assertEqual(self.mod.strip_comment('echo "$(echo "fix #12")" # tail'), 'echo "$(echo "fix #12")" ')
        self.assertEqual(self.mod.strip_comment("echo ${x:- #}"), "echo ${x:- #}")
        self.assertEqual(self.mod.join_continuations("ls # comment \\\necho b"), "ls # comment \\\necho b")
        self.assertEqual(self.mod.join_continuations("echo a \\\nb"), "echo a b")

    def test_benign_comments_and_heredoc_substitutions_allowed(self):
        for cmd in (
            "ls # it's fine\necho ok",
            "echo 'a # b' && echo foo#bar && echo $#",
            "gh pr comment 5 --body \"$(cat <<'EOF'\nfix(guard): don't break\nEOF\n)\"",
            'echo "$(echo "fix #12")" && echo ok',
            "echo ${x:- #} && echo ok",
        ):
            with self.subTest(cmd=cmd):
                self.assertAllowed(cmd)


class DumpKeychainAndGhPrMerge(GuardTest):
    """#3649 (consolidated into #3621): refuse security dump-keychain -d and gh pr -R/--repo merge."""

    def setUp(self):
        super().setUp()
        self.approval_dir = os.path.join(self.home, ".config", "sample")
        os.makedirs(self.approval_dir)
        self.approval = os.path.join(self.approval_dir, "approval.json")
        self.cfg_path = os.path.join(self.home, "guard-config.json")
        with open(self.cfg_path, "w") as f:
            json.dump({"approval_namespace": "sample"}, f)
        self.extra_env = {"GUARD_CONFIG": self.cfg_path}

    def test_dump_keychain_decrypt_flag_denied(self):
        for cmd in (
            "security dump-keychain -d",
            "security dump-keychain -ad",
            "security dump-keychain -da",
            "security dump-keychain -r -d",
            "security dump-keychain login.keychain-db -d",
            "security -v dump-keychain -d",
            "security -l dump-keychain -d",
            "security -- dump-keychain -d",
            "security -p myprompt dump-keychain -d",
            "security -pmyprompt dump-keychain -d",
            "security -vp myprompt dump-keychain -ad",
            "security -vpmyprompt dump-keychain -ad",
            "security -vlqp myprompt dump-keychain -d",
            "security -lp myprompt dump-keychain -d",
            "security -pv dump-keychain -d",
            "/usr/bin/security dump-keychain -d",
            "bash -c 'security dump-keychain -d'",
        ):
            with self.subTest(cmd=cmd):
                reason = self.assertDenied(cmd, "security dump-keychain")
                self.assertIn("without `-d`", reason)

    def test_safe_security_commands_still_allowed(self):
        for cmd in (
            "security dump-keychain",
            "security -l dump-keychain",
            "security -- dump-keychain",
            "security -vp myprompt dump-keychain",
            "security dump-keychain -a",
            "security dump-keychain -r",
            "security dump-keychain login.keychain-db",
            "security dump-keychain -- -d",
            "security find-generic-password -s x",
        ):
            with self.subTest(cmd=cmd):
                self.assertAllowed(cmd)
        for cmd in (
            "security find-generic-password -w -s x",
            "security -l find-generic-password -w -s x",
            "security -- find-generic-password -w -s x",
            "security -vp myprompt find-generic-password -w -s x",
            "security -pv find-generic-password -w -s x",
        ):
            with self.subTest(cmd=cmd):
                self.assertDenied(cmd, "-w")

    def test_gh_pr_merge_with_repo_flag_refused(self):
        for cmd in (
            "gh pr -R owner/repo merge 12",
            "gh pr -Rowner/repo merge 12",
            "gh pr -R=owner/repo merge 12",
            "gh pr --repo owner/repo merge 12 --squash",
            "gh pr --repo=owner/repo merge 12 --squash",
            "gh -R owner/repo pr merge 12",
        ):
            with self.subTest(cmd=cmd):
                self.assertDenied(cmd, "ship.sh")

    def test_gh_pr_merge_admin_with_repo_flag_requires_merge_approval(self):
        admin_cmds = (
            "gh pr -R owner/repo merge 12 --admin",
            "gh pr --repo owner/repo merge 12 --admin",
            "gh pr --repo=owner/repo merge 12 --admin",
            "gh -R owner/repo pr merge 12 --admin=true",
        )
        for cmd in admin_cmds:
            with self.subTest(phase="no-approval", cmd=cmd):
                self.assertDenied(cmd, "owner-approve.sh merge")

        now = int(time.time())
        with open(self.approval, "w") as f:
            json.dump({"scope": "merge", "target": None, "created_at": now, "expires_at": now + 3600}, f)
        for cmd in admin_cmds:
            with self.subTest(phase="approved", cmd=cmd):
                self.assertAllowed(cmd)
        self.assertDenied("gh pr -R owner/repo merge 12", "ship.sh")
        self.assertDenied("gh pr -R owner/repo merge 12 --admin=false", "ship.sh")

    def test_gh_pr_non_merge_commands_still_allowed(self):
        for cmd in (
            "gh pr -R owner/repo view 12",
            "gh pr --repo owner/repo view 12",
            "gh pr --repo=owner/repo view 12",
            "gh pr list --search merge",
            'gh pr list -R owner/repo --search "pr merge"',
            "gh pr -R owner/repo list --search merge",
        ):
            with self.subTest(cmd=cmd):
                self.assertAllowed(cmd)


if __name__ == "__main__":
    unittest.main()
