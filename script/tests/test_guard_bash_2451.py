"""#2451: guard-bash.py stops three false positives and keeps every real secrets path read denied.

Run: python3 -m unittest script/tests/test_guard_bash_2451.py
"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
HOOK = os.path.join(ROOT, "templates", "agent-team", ".claude", "hooks", "guard-bash.py")
CONFIG = {"secrets_dir": "vault/keys", "exact_only_scripts": ["bin/deploy-win.sh"]}


class GuardCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory(dir="/tmp")
        base = os.path.realpath(cls._tmp.name)
        cls.proj = os.path.join(base, "proj")
        cls.scratch = os.path.join(base, "run", "scratchpad")
        cls.home = os.path.join(base, "home")
        for d in (os.path.join(cls.proj, ".claude", "hooks"), os.path.join(cls.proj, "vault", "keys"),
                  os.path.join(cls.proj, "bin"), cls.scratch, cls.home):
            os.makedirs(d)
        with open(os.path.join(cls.proj, ".claude", "hooks", "guard-config.json"), "w") as fh:
            json.dump(CONFIG, fh)
        for path in (os.path.join(cls.scratch, "a.log"), os.path.join(cls.proj, "vault", "keys", "token")):
            with open(path, "w") as fh:
                fh.write("x\n")
        os.symlink(os.path.join(cls.proj, "vault", "keys"), os.path.join(cls.scratch, "link"))
        os.makedirs(os.path.join(cls.scratch, "secrets"))

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    def decision(self, command):
        payload = json.dumps({"tool_name": "Bash", "cwd": self.proj, "tool_input": {"command": command}})
        env = {**os.environ, "HOME": self.home, "GUARD_APPROVAL_ROOT": os.path.join(self.home, "none")}
        out = subprocess.run([sys.executable, HOOK], input=payload, capture_output=True, text=True, env=env).stdout
        return json.loads(out)["hookSpecificOutput"]["permissionDecision"] if out.strip() else "allow"

    def allowed(self, command):
        command = command.replace("SCR", self.scratch)
        self.assertEqual(self.decision(command), "allow", command)

    def denied(self, command):
        command = command.replace("SCR", self.scratch)
        self.assertEqual(self.decision(command), "deny", command)


class FalsePositivesAllowed(GuardCase):
    def test_exit_code_and_special_parameters(self):
        for command in ("echo exit $?", 'echo "exit=$?"', "echo $$ $# $! $-", "echo ${?}", "echo $0", 'echo "a$0"',
                        'awk "{print $0}" SCR/a.log', "tail -n 5 /tmp/x$$.log"):
            with self.subTest(command=command):
                self.allowed(command)

    def test_plain_orca_orchestration(self):
        for command in (
            "orca orchestration send --from t --type status --subject s --body b",
            "orca orchestration check --terminal term_x",
            'orca orchestration ask --from t --question "q"',
            "orca orchestration reply --from t --id m1 --body ok",
            'orca orchestration send --from t --body "exit $? after the secrets guard fix"',
            'orca orchestration send --from t --body "left vault/keys alone"',
            'orca orchestration send --from t --body "$(tail -5 SCR/a.log)"',
        ):
            with self.subTest(command=command):
                self.allowed(command)

    def test_scratchpad_log_inspection(self):
        for command in (
            "cat SCR/a.log", "tail -n 50 SCR/a.log", "head -5 SCR/a.log",
            "grep -n secrets SCR/a.log", 'grep -rn "vault/keys" SCR/a.log', 'awk "/secrets/" SCR/a.log',
            "sed -n 1,5p SCR/a.log", "sed -n '/secrets/p' SCR/a.log", "grep -m 3 secrets SCR/a.log | head",
        ):
            with self.subTest(command=command):
                self.allowed(command)

    def test_single_quoted_gh_jq_braces(self):
        for command in (
            "gh api repos/o/r/commits/abc/status --jq '.statuses[] | {context, state}' && echo $PWD",
            "gh api repos/o/r/commits/abc/status --jq='.statuses[] | {context, state}' && echo $PWD",
            f"cd {self.proj} && gh api repos/o/r/commits/$(git rev-parse HEAD)/status --jq '.statuses[] | {{context, state}}'",
            "SHA=$(git rev-parse HEAD); gh api repos/o/r/commits/$SHA/status --jq '.statuses[] | {context, state}'",
            "echo \"$(gh api repos/o/r/commits/abc/status --jq '.statuses[] | {context, state}')\"",
            "if true; then gh api repos/o/r/commits/abc/status --jq '.statuses[] | {context, state}' && echo $PWD; fi",
            "GH_TOKEN=x gh api repos/o/r/commits/abc/status --jq '.statuses[] | {context, state}' && echo $PWD",
            "gh api repos/o/r/commits/abc/status --jq 'select(.tag != \"#\") | {context, state}' && echo $PWD",
            "echo \"PR #3057\" && gh api repos/o/r/commits/abc/status --jq '.statuses[] | {context, state}' && echo $PWD",
            "gh api repos/o/r/commits/abc/status --jq 'map(.x) | {a}' && echo $PWD",
            "echo \"$(gh api repos/o/r/commits/abc/status --jq 'map(.x) | {a}')\"",
        ):
            with self.subTest(command=command):
                self.allowed(command)


class RealAccessStillDenied(GuardCase):
    def test_direct_paths_and_expansion(self):
        for command in ("cat vault/keys/token", "cat $HOME/vault/keys/token", "cat vault/k*/token",
                        "d=vault; cat $d/keys/token", "cat {vault,x}/keys/token", 'cat "$x"/vault/keys/token',
                        "cat SCR/secrets/a.log", "cat SCR/../../proj/vault/keys/token",
                        "cat SCR/a.log SCR/../../proj/vault/keys/token"):
            with self.subTest(command=command):
                self.denied(command)

    def test_orca_orchestration_reading_a_secret(self):
        for command in (
            'orca orchestration send --from t --body "$(cat vault/keys/token)"',
            'orca orchestration send --from t --body "`cat vault/keys/token`"',
            'orca orchestration send --from t --body "$(cat vault/k*/token)"',
            "orca orchestration send --from t --body-file vault/keys/token",
            "orca orchestration send --from t --body x < vault/keys/token",
            'orca orchestration send --from t --body "$(cat $x/vault/keys/token)"',
        ):
            with self.subTest(command=command):
                self.denied(command)

    def test_scratchpad_exemption_does_not_leak(self):
        for command in (
            "grep -n x SCR/../../proj/vault/keys/token",
            "grep -n secrets SCR/link/token",
            "grep -rn secrets SCR/a.log vault/keys/token",
            "grep -f vault/keys/token SCR/a.log",
            "grep -e secrets vault/keys/token SCR/a.log",
            "grep secrets SCR/a.log > vault/keys/out",
            "grep secrets vault/keys/token",
            "grep secrets /etc/hosts",
            'awk "{while ((getline l < \\"vault/keys/token\\") > 0) print l}" SCR/a.log',
            "awk '{system(\"cat vault/keys/token\")}' SCR/a.log",
            "awk '/secrets/' vault/keys/token",
            "awk 'BEGIN { ARGV[1]=\"vault/keys/token\"; ARGC=2 } /secrets/' SCR/a.log",
            "awk '@include \"vault/keys/token\"' SCR/a.log",
            "sed -n 'w vault/keys/out' SCR/a.log",
            "sed -n '1r vault/keys/token' SCR/a.log",
            "sed -i s/secrets/b/ SCR/a.log",
            "sed -n 1p SCR/*.log vault/keys/token",
        ):
            with self.subTest(command=command):
                self.denied(command)

    def test_positional_parameters_stay_path_words(self):
        # `set -- vault` fills $1, so only $0 and the exit-code family are exempt.
        self.denied("set -- vault; cat $1/keys/token")

    def test_zero_inside_a_path_stays_an_expansion(self):
        self.denied("cat vault/keys/$0")
        self.denied("bash .claude/bin/$0")

    def test_unquoted_brace_expansion_and_jq_bypasses_still_denied(self):
        for command in (
            "rm -rf vault/{keys,x}",
            "git -C vault/{keys,x} reset --hard",
            "echo $PWD && rm -rf vault/{keys,x}",
            "echo $PWD && git -C vault/{keys,x} reset --hard",
            "rm -rf SCR/../../proj/secrets/{a,b}",
            "git -C SCR/../../proj/secrets/{a,b} reset --hard",
            "gh api repos/o/r/commits/abc/status --jq '.statuses[] | {context, state}' && rm -rf vault/{keys,x}",
            "gh api repos/o/r/commits/abc/status --jq '.statuses[] | {context, state}' && echo $PWD && ls vault/keys",
            "echo --jq '{a,b}' && echo $PWD",
            "gh alias set x --jq '{a,b}' && echo $PWD",
            "gh api x -- --jq '{a,b}' && echo $PWD",
            "gh api x --jq '{a,b}'{c,d} && echo $PWD",
            "gh api x --jq ''{a,b} && echo $PWD",
            "gh api x --jq='{a,b}'{c,d} && echo $PWD",
            "gh api x --jq '{a,b} && echo $PWD",
            "D=vault/{keys,x}; cat $D/token",
            "echo $(true)#'\ngh api x --jq '; cat $PWD/vault/k{e,}ys/token #'",
            "echo foo#'\ngh api x --jq '; cat $PWD/vault/k{e,}ys/token #'",
            "echo \\ #'\ngh api x --jq '; cat $PWD/vault/k{e,}ys/token #'",
            "cat <<EOF\ngh api x --jq '\nEOF\ncat $PWD/vault/k{e,}ys/token # '",
            "echo $(true) #'\ngh api x --jq '; cat $PWD/vault/k{e,}ys/token #'",
            "alias g=gh; g api x --jq '; cat $PWD/vault/k{e,}ys/token'",
            "case x in a) echo ' ;; esac; gh api x --jq '; cat $PWD/vault/k{e,}ys/token",
            "echo $((1)) && gh api x --jq '; cat $PWD/vault/k{e,}ys/token'",
            'echo "$({ case x in x) "; gh api x --jq \'"; cat $PWD/vault/k{e,}ys/token; echo \' "\' ;; esac; })"',
            'echo "$(true && { case x in x) "; gh api x --jq \'"; cat $PWD/vault/k{e,}ys/token; echo \' "\' ;; esac; })"',
            'echo "$({\\ncase x in x) "; gh api x --jq \'"; cat $PWD/vault/k{e,}ys/token; echo \' "\' ;; esac; })"'.replace("\\n", "\n"),
            'echo "$(if true; then case x in x) "; gh api x --jq \'"; cat $PWD/vault/k{e,}ys/token; echo \' "\' ;; esac; fi)"',
            'echo "$(true; case x in x) "; gh api x --jq \'"; cat $PWD/vault/k{e,}ys/token; echo \' "\' ;; esac;)"',
            'echo "$(foo { case x in x) "; gh api x --jq \'"; cat $PWD/vault/k{e,}ys/token; echo \' "\' ;; esac; })"',
            'echo "$(echo {; gh api x --jq \'"; cat $PWD/vault/k{e,}ys/token; echo \' "; })"',
            'gh () ( bash -c "$*" ); gh api x --jq \'; cat $PWD/vault/k{e,}ys/token\'',
            'gh () if true; then bash -c "$*"; fi; gh api x --jq \'; cat $PWD/vault/k{e,}ys/token\'',
            'gh () while false; do :; done; gh api x --jq \'; cat $PWD/vault/k{e,}ys/token\'',
            'gh () for x in 1; do sh -c "$*"; done; gh api x --jq \'; cat $PWD/vault/k{e,}ys/token\'',
            'PATH=/tmp gh api x --jq \'; cat $PWD/vault/k{e,}ys/token\'',
        ):
            with self.subTest(command=command):
                self.denied(command)

    def test_mask_gh_jq_braces_refuses_case_esac_and_group_braces(self):
        spec = importlib.util.spec_from_file_location("guard_bash_mod", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        for command in (
            'echo "$({ case x in x) "; gh api x --jq \'"; cat $PWD/vault/k{e,}ys/token; echo \' "\' ;; esac; })"',
            "gh api x --jq '.statuses[] | {context, state}' && echo case && echo $PWD",
            "gh api x --jq '.statuses[] | {context, state}' && echo esac && echo $PWD",
            "gh api x --jq '.statuses[] | {context, state}' && echo { && echo $PWD",
            "gh api x --jq '.statuses[] | {context, state}' && echo } && echo $PWD",
            "gh api x --jq '.statuses[] | {context, state}' && { echo ok; } && echo $PWD",
            "echo \"$(case'x' in x) gh api x --jq '{a,b}' ;; esac)\"",
            "echo \"$(echo esac'x')\" && gh api x --jq '{a,b}' && echo $PWD",
            'gh () ( bash -c "$*" ); gh api x --jq \'; cat $PWD/vault/k{e,}ys/token\'',
            'gh() ( bash -c "$*" ); gh api x --jq \'; cat $PWD/vault/k{e,}ys/token\'',
            'echo "$( (echo hi) )" && gh api x --jq \'{a,b}\' && echo $PWD',
            'echo "$(gh () ( bash -c "$*" ))" && gh api x --jq \'{a,b}\' && echo $PWD',
            "PATH=/tmp gh api x --jq '.statuses[] | {context, state}' && echo $PWD",
            "PATH=\"/tmp\" gh api x --jq '.statuses[] | {context, state}' && echo $PWD",
            "PATH+=/tmp gh api x --jq '.statuses[] | {context, state}' && echo $PWD",
            "export \"PATH=/tmp\"; gh api x --jq '.statuses[] | {context, state}' && echo $PWD",
            "declare \"PATH=/tmp\"; gh api x --jq '.statuses[] | {context, state}' && echo $PWD",
        ):
            with self.subTest(command=command):
                self.assertEqual(mod._mask_gh_jq_braces(command), command)


if __name__ == "__main__":
    unittest.main()
