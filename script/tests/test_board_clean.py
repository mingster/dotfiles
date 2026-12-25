#!/usr/bin/env python3
"""Rules for cleaning a Done card after 30 minutes."""
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import unittest.mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("board_clean", ROOT / "script" / "board-clean.py")
clean = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(clean)

NOW = 1_800_000_000_000
WINDOW = 30 * 60 * 1000
OLD = NOW - WINDOW


def tree(**kwargs):
    base = {
        "path": "/w/a",
        "branch": "refs/heads/feat",
        "workspaceStatus": "completed",
        "isMainWorktree": False,
        "projectId": "github:acme/app",
        "lastActivityAt": OLD,
    }
    base.update(kwargs)
    return base


def released(path="/w/a"):
    return {"state": "succeeded", "liveness": "exited", "terminalState": "released", "workspace": "repo::" + path}


def failed(path="/w/a"):
    return {"state": "failed", "liveness": "exited", "terminalState": "released", "workspace": "repo::" + path}


def stopped(path="/w/a"):
    return {"state": "stopped", "liveness": "exited", "workspace": "repo::" + path}


def working(path="/w/a"):
    return {"state": "ready", "outcome": "in_progress", "liveness": "live", "terminalState": "active", "workspace": "repo::" + path}


HEAD = "a" * 40
OTHER = "b" * 40


def facts(dirty=False, unpushed=False, unmerged=False, pr=None, head=None, pr_heads=None):
    found = {"dirty": dirty, "unpushed": unpushed, "unmerged": unmerged, "head": head}
    if pr is not None:
        found["pr"] = pr
        found["pr_heads"] = pr_heads or []
    return found


def decide(card, workers, card_facts=None, since=OLD, now=NOW):
    return clean.keep_reason(card, workers, card_facts if card_facts is not None else facts(), now, since, WINDOW)


class KeepOrClean(unittest.TestCase):
    def test_young_card_stays(self):
        self.assertEqual(decide(tree(), [released()], since=NOW - 60_000), "Done for less than 30 minutes")

    def test_card_done_for_exactly_30_minutes_is_cleaned(self):
        self.assertIsNone(decide(tree(), [released()], since=NOW - WINDOW))

    def test_one_millisecond_early_stays(self):
        self.assertEqual(
            decide(tree(), [released()], since=NOW - WINDOW + 1),
            "Done for less than 30 minutes",
        )

    def test_main_checkout_stays(self):
        self.assertEqual(decide(tree(isMainWorktree=True), [released()]), "main checkout")

    def test_archive_branch_stays(self):
        self.assertEqual(decide(tree(branch="refs/heads/archive/old"), [released()]), "archive branch")

    def test_protected_branch_stays(self):
        self.assertEqual(decide(tree(branch="refs/heads/staging"), [released()]), "protected branch")

    def test_coordinator_worktree_stays(self):
        row = released()
        row["projection"] = {"role": "elon"}
        self.assertEqual(decide(tree(), [row]), "coordinator worktree")

    def test_lead_worktree_stays(self):
        self.assertEqual(decide(tree(path="/trees/lead-queue"), [released("/trees/lead-queue")]), "lead worktree")

    def test_unreleased_worker_stays(self):
        self.assertEqual(decide(tree(), [working()]), "unreleased worker")

    def test_unknown_worker_stays(self):
        self.assertEqual(decide(tree(), [{"state": "mystery", "workspace": "repo::/w/a"}]), "unreleased worker")

    def test_unsaved_changes_stay(self):
        self.assertEqual(decide(tree(), [released()], facts(dirty=True)), "unsaved changes")

    def test_unreadable_changes_stay(self):
        self.assertEqual(decide(tree(), [released()], {"dirty": None, "unpushed": False}), "unsaved changes unreadable")

    def test_commits_not_on_any_remote_stay(self):
        self.assertEqual(decide(tree(), [released()], facts(unpushed=True)), "commits not on any remote")

    def test_unreadable_commits_stay(self):
        self.assertEqual(decide(tree(), [released()], {"dirty": False, "unpushed": None}), "commit reachability unreadable")

    def test_pushed_unmerged_branch_with_no_pr_stays(self):
        for row in (released(), failed(), stopped()):
            self.assertEqual(
                decide(tree(), [row], facts(unmerged=True, pr="none")),
                "pushed branch not merged and has no PR",
            )

    def test_pushed_branch_with_an_open_pr_stays(self):
        self.assertEqual(decide(tree(), [released()], facts(unmerged=True, pr="open")), "open PR")

    def test_unknown_pr_state_stays(self):
        self.assertEqual(decide(tree(), [released()], facts(unmerged=True)), "PR state unreadable")

    def test_unreadable_unmerged_stays(self):
        self.assertEqual(
            decide(tree(), [released()], {"dirty": False, "unpushed": False, "unmerged": None}),
            "commit reachability unreadable",
        )

    def test_squash_merged_or_closed_pr_branch_is_cleaned(self):
        for pr in ("merged", "closed"):
            self.assertIsNone(decide(tree(), [released()], facts(unmerged=True, pr=pr)), pr)

    def test_squash_merged_pr_whose_remote_branch_is_gone_is_cleaned(self):
        found = facts(unpushed=True, unmerged=True, pr="merged", head=HEAD, pr_heads=[HEAD])
        self.assertIsNone(decide(tree(), [released()], found))

    def test_closed_pr_whose_remote_branch_is_gone_is_cleaned(self):
        found = facts(unpushed=True, unmerged=True, pr="closed", head=HEAD, pr_heads=[HEAD])
        self.assertIsNone(decide(tree(), [released()], found))

    def test_local_commits_after_the_pr_head_stay(self):
        for pr in ("merged", "closed"):
            found = facts(unpushed=True, unmerged=True, pr=pr, head=OTHER, pr_heads=[HEAD])
            self.assertEqual(decide(tree(), [released()], found), "commits after PR head", pr)

    def test_unpushed_commits_with_no_pr_or_an_open_pr_stay(self):
        for pr in ("none", "open", None):
            found = facts(unpushed=True, unmerged=True, pr=pr, head=HEAD, pr_heads=[HEAD])
            self.assertEqual(decide(tree(), [released()], found), "commits not on any remote", pr)

    def test_unpushed_commits_stay_when_either_head_is_unknown(self):
        for head, pr_heads in ((None, [HEAD]), (HEAD, []), (None, [])):
            found = facts(unpushed=True, unmerged=True, pr="merged", head=head, pr_heads=pr_heads)
            self.assertEqual(decide(tree(), [released()], found), "commits not on any remote")

    def test_a_matching_pr_head_never_overrides_the_other_guards(self):
        found = facts(unpushed=True, unmerged=True, pr="merged", head=HEAD, pr_heads=[HEAD])
        self.assertEqual(decide(tree(), [released()], dict(found, dirty=True)), "unsaved changes")
        self.assertEqual(decide(tree(), [working()], found), "unreleased worker")
        self.assertEqual(decide(tree(path="/w/lead-1"), [released("/w/lead-1")], found), "lead worktree")
        self.assertEqual(decide(tree(coordinator=True), [released()], found), "coordinator worktree")
        self.assertEqual(decide(tree(branch="refs/heads/staging"), [released()], found), "protected branch")

    def test_rm_worktree_stays_until_release_of_a_throwaway_branch(self):
        self.assertEqual(
            decide(tree(path="/trees/rm-keep", branch="refs/heads/feat"), [released("/trees/rm-keep")]),
            "rm worktree",
        )

    def test_clean_released_card_goes(self):
        self.assertIsNone(decide(tree(), [released()]))

    def test_failed_card_is_cleaned_when_the_guards_pass(self):
        self.assertIsNone(decide(tree(), [failed()]))

    def test_stopped_card_is_cleaned_when_the_guards_pass(self):
        self.assertIsNone(decide(tree(), [stopped()]))

    def test_failed_card_with_unpushed_work_stays(self):
        self.assertEqual(decide(tree(), [failed()], facts(unpushed=True)), "commits not on any remote")

    def test_stopped_card_with_unsaved_changes_stays(self):
        self.assertEqual(decide(tree(), [stopped()], facts(dirty=True)), "unsaved changes")

    def test_throwaway_branch_is_deleted_after_release_even_with_local_commits(self):
        for branch in ("verify-1", "qa-7", "rm-3"):
            card = tree(branch="refs/heads/" + branch)
            self.assertIsNone(decide(card, [released()], facts(unpushed=True)), branch)

    def test_throwaway_branch_with_unsaved_changes_stays(self):
        card = tree(branch="refs/heads/verify-1")
        self.assertEqual(decide(card, [released()], facts(dirty=True, unpushed=True)), "unsaved changes")

    def test_unreleased_throwaway_branch_stays(self):
        card = tree(branch="refs/heads/qa-1")
        self.assertEqual(decide(card, [working()]), "unreleased worker")

    def test_failed_throwaway_with_local_commits_stays(self):
        card = tree(branch="refs/heads/rm-9")
        self.assertEqual(decide(card, [failed()], facts(unpushed=True)), "commits not on any remote")

    def test_released_rm_worktree_on_an_rm_branch_is_cleaned(self):
        card = tree(path="/trees/rm-3", branch="refs/heads/rm-3")
        self.assertIsNone(decide(card, [released("/trees/rm-3")], facts(unpushed=True)))


class HostAndAge(unittest.TestCase):
    def test_dispatch_host_wins(self):
        row = released()
        row["projection"] = {"host": {"id": "blueDevil"}}
        self.assertEqual(clean.dispatch_environment([row], "local"), ("blueDevil", None))

    def test_listed_environment_is_the_fallback(self):
        self.assertEqual(clean.dispatch_environment([released()], ""), ("local", None))

    def test_local_host_id_keeps_the_listed_environment(self):
        row = released()
        row["projection"] = {"host": {"id": "local"}}
        row["host"] = "local"
        self.assertEqual(clean.dispatch_environment([row], "up"), ("up", None))

    def test_top_level_host_names_the_machine(self):
        row = released()
        row["host"] = "blueDevil"
        self.assertEqual(clean.dispatch_environment([row], "local"), ("blueDevil", None))

    def test_disagreeing_dispatch_hosts_stay(self):
        one = released()
        one["projection"] = {"host": {"id": "up"}}
        two = released()
        two["projection"] = {"host": {"id": "down"}}
        self.assertEqual(clean.dispatch_environment([one, two], "up"), ("up", "dispatch hosts disagree"))

    def test_stamp_beats_a_later_last_activity(self):
        stamps = {"local\t/w/a": OLD}
        card = tree(lastActivityAt=NOW)
        self.assertEqual(clean.resolve_since(card, "local", stamps, NOW), OLD)

    def test_last_activity_is_the_age_when_there_is_no_stamp(self):
        self.assertEqual(clean.resolve_since(tree(lastActivityAt=OLD), "local", {}, NOW), OLD)

    def test_missing_age_starts_at_now(self):
        card = tree()
        del card["lastActivityAt"]
        self.assertEqual(clean.resolve_since(card, "local", {}, NOW), NOW)


class Probe(unittest.TestCase):
    def test_text_from_a_real_terminal_read(self):
        # Captured from `orca terminal read --json` on a paired host.
        data = json.loads((ROOT / "script" / "tests" / "fixtures" / "orca-terminal-read-probe.json").read_text())
        text = clean.text_from_read(data)
        self.assertIn("dirty:1\nunpushed:1", text)
        self.assertEqual(clean.parse_probe(text)["dirty"], True)
        self.assertEqual(clean.parse_probe(text)["unpushed"], True)

    def test_parse_probe(self):
        self.assertEqual(
            clean.parse_probe("dirty:0\nunpushed:4\nhead:%s\nunmerged:4\n" % HEAD),
            {"dirty": False, "unpushed": True, "unmerged": True, "head": HEAD, "done": True},
        )
        self.assertEqual(
            clean.parse_probe("dirty:2\nunpushed:unknown\n"),
            {"dirty": True, "unpushed": None, "unmerged": None, "head": None, "done": False},
        )
        for bad in ("unknown", "%s", HEAD[:12], HEAD + "z"):
            self.assertIsNone(clean.parse_probe("head:" + bad)["head"], bad)
        self.assertEqual(clean.parse_probe("unmerged:unknown")["done"], True)

    def test_probe_command_keeps_the_shell_open(self):
        self.assertNotIn("exit", clean.PROBE_COMMAND)

    def test_remote_probe_reads_and_closes_the_terminal(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = pathlib.Path(tmp) / "orca.log"
            fake = pathlib.Path(tmp) / "orca"
            fake.write_text(textwrap.dedent("""\
                #!/usr/bin/env bash
                printf '%s\\n' "$*" >> "$ORCA_LOG"
                reads="$(dirname "$ORCA_LOG")/reads"
                case "$*" in
                  'terminal create '*) echo '{"ok":true,"result":{"terminal":{"handle":"probe-1"}}}' ;;
                  'terminal read '*)
                    if [ -f "$reads" ]; then
                      echo '{"ok":true,"result":{"terminal":{"handle":"probe-1","status":"running","tail":["$ d=...","dirty:0","unpushed:2","head:%s","unmerged:2","",">"]}}}'
                    else
                      touch "$reads"
                      echo '{"ok":true,"result":{"terminal":{"handle":"probe-1","status":"running","tail":["$ d=..."]}}}'
                    fi ;;
                  'terminal close '*) echo '{"ok":true,"result":{}}' ;;
                  *) echo "unexpected $*" >&2; exit 1 ;;
                esac
                """).replace("head:%s", "head:" + HEAD))
            fake.chmod(0o755)
            previous = os.environ.get("ORCA_CLI_COMMAND")
            os.environ["ORCA_CLI_COMMAND"] = str(fake)
            os.environ["ORCA_LOG"] = str(log)
            original_pause = clean.pause
            clean.pause = lambda: None
            try:
                found = clean.remote_facts("/remote/verify", "up")
            finally:
                clean.pause = original_pause
                if previous is None:
                    os.environ.pop("ORCA_CLI_COMMAND", None)
                else:
                    os.environ["ORCA_CLI_COMMAND"] = previous
                os.environ.pop("ORCA_LOG", None)
            self.assertEqual(found, {"dirty": False, "unpushed": True, "unmerged": True, "head": HEAD})
            text = log.read_text()
            self.assertEqual(text.count("terminal read "), 2)
            self.assertIn("terminal create --worktree path:/remote/verify --command", text)
            self.assertIn("--environment up", text)
            self.assertIn("terminal close --terminal probe-1 --environment up", text)
            self.assertNotIn("unexpected", text)


def sha(repo, ref="HEAD"):
    return subprocess.run(["git", "-C", str(repo), "rev-parse", ref], check=True, capture_output=True, text=True).stdout.strip()


class LocalGit(unittest.TestCase):
    def test_dirty_and_unpushed(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = pathlib.Path(tmp) / "repo"
            origin = pathlib.Path(tmp) / "origin"
            subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
            subprocess.run(["git", "init", "-q", "-b", "main", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "T"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "initial", "--allow-empty"], check=True)
            subprocess.run(["git", "-C", str(repo), "remote", "add", "origin", str(origin)], check=True)
            subprocess.run(["git", "-C", str(repo), "push", "-q", "-u", "origin", "main"], check=True)
            subprocess.run(["git", "-C", str(repo), "switch", "-qc", "feat"], check=True)
            self.assertEqual(
                clean.local_git_facts(str(repo)), {"dirty": False, "unpushed": False, "unmerged": False, "head": sha(repo)},
            )
            (repo / "note").write_text("dirty\n")
            self.assertEqual(clean.local_git_facts(str(repo))["dirty"], True)
            (repo / "note").unlink()
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "local", "--allow-empty"], check=True)
            self.assertEqual(
                clean.local_git_facts(str(repo)), {"dirty": False, "unpushed": True, "unmerged": True, "head": sha(repo)},
            )
            # Pushed but never merged: on a remote ref, yet only on its own.
            subprocess.run(["git", "-C", str(repo), "push", "-q", "-u", "origin", "feat"], check=True)
            self.assertEqual(
                clean.local_git_facts(str(repo)), {"dirty": False, "unpushed": False, "unmerged": True, "head": sha(repo)},
            )
            subprocess.run(["git", "-C", str(repo), "push", "-q", "origin", "feat:main"], check=True)
            subprocess.run(["git", "-C", str(repo), "fetch", "-q", "origin"], check=True)
            self.assertEqual(
                clean.local_git_facts(str(repo)), {"dirty": False, "unpushed": False, "unmerged": False, "head": sha(repo)},
            )

    def test_remote_probe_command_agrees_with_local_facts(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = pathlib.Path(tmp) / "repo"
            origin = pathlib.Path(tmp) / "origin"
            subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
            subprocess.run(["git", "init", "-q", "-b", "main", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "T"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "initial", "--allow-empty"], check=True)
            subprocess.run(["git", "-C", str(repo), "remote", "add", "origin", str(origin)], check=True)
            subprocess.run(["git", "-C", str(repo), "push", "-q", "-u", "origin", "main"], check=True)
            subprocess.run(["git", "-C", str(repo), "switch", "-qc", "feat"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "local", "--allow-empty"], check=True)
            subprocess.run(["git", "-C", str(repo), "push", "-q", "-u", "origin", "feat"], check=True)
            out = subprocess.run(
                ["bash", "-c", clean.PROBE_COMMAND], cwd=repo, capture_output=True, text=True, check=True,
            ).stdout
            self.assertEqual(out, "dirty:0\nunpushed:0\nhead:%s\nunmerged:1\n" % sha(repo))


class PullRequestLookup(unittest.TestCase):
    def lookup(self, rows):
        with unittest.mock.patch.object(clean.board(), "gh_json", return_value=rows) as gh:
            found = clean.pr_facts("acme/app", "feat")
        self.assertIn("state,headRefOid", gh.call_args[0][0])
        return found

    def test_finished_prs_report_their_heads(self):
        rows = [{"state": "MERGED", "headRefOid": HEAD}, {"state": "CLOSED", "headRefOid": OTHER}]
        self.assertEqual(self.lookup(rows), {"pr": "merged", "pr_heads": [HEAD, OTHER]})

    def test_an_open_pr_on_the_branch_wins(self):
        rows = [{"state": "MERGED", "headRefOid": HEAD}, {"state": "OPEN", "headRefOid": HEAD}]
        self.assertEqual(self.lookup(rows)["pr"], "open")

    def test_no_pr_and_an_unreadable_answer(self):
        self.assertEqual(self.lookup([]), {"pr": "none", "pr_heads": []})
        self.assertEqual(self.lookup(None), {"pr": None, "pr_heads": []})

    def test_a_pr_without_a_head_proves_nothing(self):
        self.assertEqual(self.lookup([{"state": "MERGED"}]), {"pr": "merged", "pr_heads": []})


class SquashMergedWorktree(unittest.TestCase):
    """The whole script on a real repo: the PR was squash merged and its remote branch deleted."""

    def setUp(self):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.root = pathlib.Path(holder.name).resolve()
        self.repo, self.wt = self.root / "repo", self.root / "feat"
        env = {"GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"}
        for who in ("AUTHOR", "COMMITTER"):
            env.update({"GIT_%s_NAME" % who: "T", "GIT_%s_EMAIL" % who: "t@example.invalid"})
        self.env = dict(os.environ, **env)
        self.env.pop("BOARD_CLEAN_FACTS", None)
        self.git(self.root, "init", "-q", "--bare", "origin")
        self.git(self.root, "init", "-q", "-b", "main", "repo")
        self.git(self.repo, "commit", "-qm", "initial", "--allow-empty")
        self.git(self.repo, "remote", "add", "origin", str(self.root / "origin"))
        self.git(self.repo, "push", "-qu", "origin", "main")
        self.git(self.repo, "worktree", "add", "-q", "-b", "feat", str(self.wt))
        (self.wt / "work").write_text("work\n")
        self.git(self.wt, "add", "work")
        self.git(self.wt, "commit", "-qm", "work")
        self.git(self.wt, "push", "-qu", "origin", "feat")
        self.pr_head = sha(self.wt)
        # The squash is another commit on main, and the remote branch and its tracking ref go.
        self.git(self.repo, "merge", "-q", "--squash", "feat")
        self.git(self.repo, "commit", "-qm", "squash")
        self.git(self.repo, "push", "-q", "origin", "main")
        self.git(self.repo, "push", "-q", "origin", "--delete", "feat")
        self.git(self.repo, "fetch", "-q", "--prune", "origin")

    def git(self, where, *args):
        subprocess.run(["git", "-C", str(where), *args], check=True, env=self.env, capture_output=True)

    def run_clean(self, state):
        cards = [tree(path=str(self.repo), branch="refs/heads/main", isMainWorktree=True, workspaceStatus="in-progress"),
                 tree(path=str(self.wt))]
        (self.root / "trees.json").write_text(json.dumps({"ok": True, "result": {"truncated": False, "worktrees": cards}}))
        (self.root / "prs.json").write_text(json.dumps([{"state": state, "headRefOid": self.pr_head}]))
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text('#!/usr/bin/env bash\ncat "%s/prs.json"\n' % self.root)
        (bin_dir / "orca").write_text(textwrap.dedent("""\
            #!/usr/bin/env bash
            case "$*" in
              'worktree list --json') cat "ROOT/trees.json" ;;
              'orchestration worker-list '*) echo '{"ok":true,"result":{"workers":[],"scope":{"source":"all"}}}' ;;
              'terminal list '*) echo '{"ok":true,"result":{"terminals":[]}}' ;;
              'worktree rm '*) git -C "ROOT/repo" worktree remove "ROOT/feat" && echo '{"ok":true,"result":{}}' ;;
              *) echo '{"ok":true,"result":{}}' ;;
            esac
            """).replace("ROOT", str(self.root)))
        for tool in bin_dir.iterdir():
            tool.chmod(0o755)
        env = dict(self.env, PATH="%s:%s" % (bin_dir, os.environ["PATH"]), ORCA_CLI_COMMAND=str(bin_dir / "orca"),
                   BOARD_DONE_STAMP=str(self.root / "stamps.json"), BOARD_CLEAN_NOW_MS=str(NOW))
        done = subprocess.run([sys.executable, str(ROOT / "script" / "board-clean.py"), "--apply"],
                              env=env, capture_output=True, text=True, check=True)
        return done.stdout + done.stderr

    def branches(self):
        return subprocess.run(["git", "-C", str(self.repo), "branch", "--format=%(refname:short)"],
                              check=True, capture_output=True, text=True).stdout.split()

    def test_the_worktree_and_its_local_branch_go(self):
        out = self.run_clean("MERGED")
        self.assertIn("clean %s " % self.wt, out)
        self.assertFalse(self.wt.exists())
        self.assertEqual(self.branches(), ["main"])
        self.assertNotIn("failed", out)

    def test_a_commit_made_after_the_merge_keeps_both(self):
        self.git(self.wt, "commit", "-qm", "later", "--allow-empty")
        out = self.run_clean("MERGED")
        self.assertIn("keep %s (commits after PR head)" % self.wt, out)
        self.assertTrue(self.wt.exists())
        self.assertIn("feat", self.branches())

    def test_an_open_pr_keeps_both(self):
        self.assertIn("keep %s (commits not on any remote)" % self.wt, self.run_clean("OPEN"))
        self.assertTrue(self.wt.exists())

    def test_a_commit_made_during_the_clean_keeps_the_branch(self):
        self.git(self.wt, "commit", "-qm", "raced", "--allow-empty")
        self.git(self.repo, "worktree", "remove", str(self.wt))
        with contextlib.redirect_stderr(io.StringIO()):
            clean.delete_local_branches(str(self.repo), "feat", False, self.pr_head)
        self.assertIn("feat", self.branches())


class WorkerInventory(unittest.TestCase):
    def setUp(self):
        self.original = clean.call

    def tearDown(self):
        clean.call = self.original

    def test_an_unbound_list_is_the_whole_inventory(self):
        def fake(_environment, *args):
            self.assertNotIn("--run", args)
            return {"ok": True, "result": {"scope": {"source": "all"}, "workers": [{"dispatchId": "d1"}]}}, ""

        clean.call = fake
        rows, err = clean.workers_for_host("")
        self.assertEqual(err, "")
        self.assertEqual(rows, [{"dispatchId": "d1"}])

    def test_a_bound_list_walks_every_run(self):
        def fake(_environment, *args):
            if args[:2] == ("orchestration", "run-list"):
                return {"ok": True, "result": {"runs": [{"id": "run-a"}, {"id": "run-b"}]}}, ""
            if "--run" in args:
                run = args[args.index("--run") + 1]
                return {"ok": True, "result": {"workers": [{"dispatchId": run}]}}, ""
            return {"ok": True, "result": {"scope": {"source": "bound"}, "workers": [{"dispatchId": "only-mine"}]}}, ""

        clean.call = fake
        rows, err = clean.workers_for_host("")
        self.assertEqual(err, "")
        self.assertEqual({row["dispatchId"] for row in rows}, {"run-a", "run-b"})

    def test_a_bound_caller_keeps_cards_when_the_run_list_fails(self):
        def fake(_environment, *args):
            if args[:2] == ("orchestration", "run-list"):
                return None, "unreachable"
            return {"ok": True, "result": {"scope": {"source": "bound"}, "workers": []}}, ""

        clean.call = fake
        rows, err = clean.workers_for_host("up")
        self.assertIsNone(rows)
        self.assertEqual(err, "unreachable")


class OwnerPrefixedThrowaway(unittest.TestCase):
    def test_owner_prefix_is_ignored_when_matching(self):
        for branch in ("verify-8559", "me/verify-8559", "me/qa-2", "me/rm-4"):
            self.assertTrue(clean.is_throwaway(branch), branch)
        for branch in ("me/feature", "me/verify", "verified-1", ""):
            self.assertFalse(clean.is_throwaway(branch), branch)

    def test_released_owner_prefixed_verifier_is_cleaned_after_squash_merge(self):
        card = tree(branch="refs/heads/me/verify-8559")
        self.assertIsNone(decide(card, [released()], facts(unpushed=True)))


class MetadataBeforeProbe(unittest.TestCase):
    def run_consider(self, card, workers, since=OLD):
        probed = []
        real_facts, real_since = clean.facts_for, clean.resolve_since
        clean.facts_for = lambda path, host, table: probed.append(path) or facts()
        clean.resolve_since = lambda *a, **k: since
        try:
            with contextlib.redirect_stdout(io.StringIO()) as out:
                result = clean.consider(card, "", {card["path"]: workers}, [card], {}, None, False, NOW, WINDOW, set())
        finally:
            clean.facts_for, clean.resolve_since = real_facts, real_since
        return result, probed, out.getvalue()

    def test_metadata_kept_cards_are_never_probed(self):
        cases = {
            "Done for less than 30 minutes": (tree(), [released()], NOW),
            "main checkout": (tree(isMainWorktree=True), [], OLD),
            "protected branch": (tree(branch="refs/heads/main"), [], OLD),
            "archive branch": (tree(branch="refs/heads/archive/x"), [], OLD),
            "coordinator worktree": (tree(coordinator=True), [], OLD),
            "lead worktree": (tree(path="/w/lead-1"), [], OLD),
            "unreleased worker": (tree(), [working()], OLD),
        }
        for reason, (card, workers, since) in cases.items():
            result, probed, out = self.run_consider(card, workers, since)
            self.assertEqual((result, probed), ("keep", []), reason)
            self.assertIn(reason, out)

    def test_a_card_that_passes_the_metadata_guards_is_probed_once(self):
        result, probed, _ = self.run_consider(tree(), [released()])
        self.assertEqual((result, probed), ("clean", ["/w/a"]))


class Report(unittest.TestCase):
    def test_dry_run_names_the_card(self):
        line = clean.report_line(False, "keep", "/w/a", "unsaved changes", "blueDevil")
        self.assertEqual(line, "[dry-run] would keep /w/a (unsaved changes) environment=blueDevil")

    def test_a_proven_branch_is_deleted_only_at_its_proven_commit(self):
        # The remote branch is gone or holds other commits, so nothing is pushed.
        self.assertEqual(clean.branch_script("/remote/main", "feat", False, HEAD),
                         "git -C '/remote/main' update-ref -d 'refs/heads/feat' '%s'; exit" % HEAD)

    def test_shell_quote_rejects_a_quote(self):
        self.assertIsNone(clean.shell_quote("bad'name"))
        self.assertEqual(clean.branch_script("/remote/main", "verify-1", True),
                         "git -C '/remote/main' branch -D 'verify-1'; git -C '/remote/main' push origin --delete 'verify-1'; exit")


class RoundBudget(unittest.TestCase):
    def tearDown(self):
        clean.DEADLINE = None

    def test_no_budget_variable_means_no_deadline(self):
        with unittest.mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("BOARD_CLEAN_BUDGET_S", None)
            clean.start_budget()
        self.assertIsNone(clean.DEADLINE)

    def test_call_cut_by_the_budget_raises_out_of_time(self):
        clean.DEADLINE = time.monotonic() + 1.5
        with self.assertRaises(clean.OutOfTime):
            clean.run_json(["sleep", "5"], 45)

    def test_call_is_not_started_with_under_one_second_left(self):
        clean.DEADLINE = time.monotonic() + 0.5
        with self.assertRaises(clean.OutOfTime):
            clean.run_json(["true"], 45)

    def test_call_that_ran_its_own_full_timeout_is_a_normal_failure(self):
        clean.DEADLINE = time.monotonic() + 60
        data, err = clean.run_json(["sleep", "5"], 1)
        self.assertIsNone(data)
        self.assertIn("timed out", err)

    def test_without_a_deadline_a_timeout_is_a_normal_failure(self):
        clean.DEADLINE = None
        data, err = clean.run_json(["sleep", "5"], 1)
        self.assertIsNone(data)
        self.assertIn("timed out", err)

    def test_board_done_calls_go_through_the_budgeted_helper(self):
        clean.DEADLINE = time.monotonic() + 1.5
        with unittest.mock.patch.object(clean.board(), "orca_bin", return_value="sh"):
            with self.assertRaises(clean.OutOfTime):
                clean.board().orca_json("-c", "sleep 5")

    def test_main_exits_0_with_the_budget_line_when_discovery_is_cut(self):
        out = io.StringIO()
        with unittest.mock.patch.dict(os.environ, {"BOARD_CLEAN_BUDGET_S": "5"}):
            with unittest.mock.patch.object(clean.board(), "worktrees_for", side_effect=clean.OutOfTime):
                with contextlib.redirect_stdout(out):
                    code = clean.main(["--dry-run"])
        self.assertEqual(code, 0)
        self.assertIn(clean.BUDGET_LINE, out.getvalue())
        self.assertIn("dry-run: clean=0 keep=0", out.getvalue())


class FleetRound(unittest.TestCase):
    """main --fleet with a fake Orca. Hosts wait on events, never on sleeps, so a serial round fails by timeout."""
    WAIT_S = 10

    def setUp(self):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.state = pathlib.Path(holder.name)
        env = {"BOARD_DONE_STAMP": str(self.state / "stamps.json"), "BOARD_CLEAN_NOW_MS": str(NOW)}
        self.start(unittest.mock.patch.dict(os.environ, env))
        for name in ("BOARD_CLEAN_BUDGET_S", "BOARD_CLEAN_FACTS", "BOARD_CLEAN_DONE_MS"):
            os.environ.pop(name, None)
        self.trees, self.workers, self.facts = {}, {}, {}
        self.calls = []
        self.start(unittest.mock.patch.object(clean, "call", self.fake_call))
        self.start(unittest.mock.patch.object(clean, "facts_for", self.fake_facts))
        self.start(unittest.mock.patch.object(clean.board(), "worktrees_for", self.fake_trees))
        self.start(unittest.mock.patch.object(
            clean.board(), "environment_ids", lambda: ([host for host in self.trees if host != "local"], "")))
        self.on_list = self.on_probe = lambda host, path="": None

    def start(self, patcher):
        patcher.start()
        self.addCleanup(patcher.stop)

    def host(self, name, *cards, workers=()):
        self.trees[name], self.workers[name] = list(cards), list(workers)

    def fake_trees(self, environment):
        host = environment or "local"
        self.on_list(host)
        return (None, "timed out") if self.trees[host] == [None] else (self.trees[host], "")

    def fake_facts(self, path, host, _table):
        self.on_probe(host, path)
        return self.facts.get(path, facts())

    def fake_call(self, environment, *args):
        host = environment or "local"
        self.calls.append((host, args))
        if args[:2] == ("orchestration", "worker-list"):
            if self.workers[host] == [None]:
                return None, "unreadable"
            return {"result": {"scope": {"source": "all"}, "workers": self.workers[host]}}, ""
        if args[:2] == ("terminal", "list"):
            return {"result": {"terminals": []}}, ""
        return {"result": {}}, ""

    def removed(self):
        return sorted((host, args[3][len("path:"):]) for host, args in self.calls if args[:2] == ("worktree", "rm"))

    def run_main(self, mode="--apply"):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(clean.main(["--fleet", mode]), 0)
        return out.getvalue()

    def reached(self, event):
        self.assertTrue(event.wait(self.WAIT_S), "the other host never got there")

    def test_hosts_are_cleaned_at_the_same_time(self):
        self.host("local")
        self.host("host-a", tree(path="/a/1"))
        self.host("host-b", tree(path="/b/1"))
        both = threading.Barrier(2)
        self.on_probe = lambda host, path: both.wait(self.WAIT_S)
        self.assertIn("applied: clean=2 keep=0 skipped_hosts=0", self.run_main())
        self.assertEqual(self.removed(), [("host-a", "/a/1"), ("host-b", "/b/1")])

    def test_one_host_cleans_one_card_at_a_time(self):
        # host-a also lists cards whose dispatch record names host-b, by a known id and by an unknown name.
        elsewhere = [dict(released("/a/on-b"), host="host-b"), dict(released("/a/on-alias"), host="alias")]
        self.host("local")
        self.host("host-a", tree(path="/a/on-b"), tree(path="/a/on-alias"),
                  *(tree(path="/a/%s" % n) for n in range(4)), workers=elsewhere)
        self.host("host-b", *(tree(path="/b/%s" % n) for n in range(4)))
        busy, most, lock = {}, {}, threading.Lock()
        real = clean.consider

        def counted(card, listed, grouped, *rest):
            host = "host-b" if card["path"].startswith("/b/") or "on-" in card["path"] else "host-a"
            with lock:
                busy[host] = busy.get(host, 0) + 1
                most[host] = max(most.get(host, 0), busy[host])
            time.sleep(0.02)
            try:
                return real(card, listed, grouped, *rest)
            finally:
                with lock:
                    busy[host] -= 1

        with unittest.mock.patch.object(clean, "consider", counted):
            self.assertIn("clean=10 keep=0", self.run_main())
        self.assertEqual(most, {"host-a": 1, "host-b": 1})
        self.assertIn(("host-b", "/a/on-b"), self.removed())

    def test_a_host_that_never_answers_does_not_hold_up_the_others(self):
        self.host("local")
        self.host("host-down", None)
        self.host("host-b", tree(path="/b/1"), tree(path="/b/2"))
        finished = threading.Event()
        real = clean.act_clean

        def cleaned(path, *rest):
            result = real(path, *rest)
            if path == "/b/2":
                finished.set()
            return result

        self.on_list = lambda host: self.reached(finished) if host == "host-down" else None
        with unittest.mock.patch.object(clean, "act_clean", cleaned):
            out = self.run_main()
        self.assertIn("board-clean: skip host-down (unreachable), retry next round\n", out)
        self.assertIn("applied: clean=2 keep=0 skipped_hosts=1", out)
        self.assertEqual({host for host, _path in self.removed()}, {"host-b"})

    def test_a_card_that_runs_on_an_unreachable_host_stays(self):
        self.host("local")
        self.host("host-a", tree(path="/a/1"), workers=[dict(released("/a/1"), host="host-down")])
        self.host("host-down", None)
        listed = threading.Event()
        self.on_list = lambda host: self.reached(listed) if host == "host-down" else None
        real = clean.workers_for_host

        def workers(environment):
            found = real(environment)
            if environment == "host-a":
                listed.set()
            return found

        with unittest.mock.patch.object(clean, "workers_for_host", workers):
            out = self.run_main()
        self.assertIn("keep /a/1 (host unreachable, retry next round) environment=host-down", out)
        self.assertEqual(self.removed(), [])

    def test_every_guard_still_holds_with_hosts_in_parallel(self):
        self.host("local")
        self.host("host-a", tree(path="/a/dirty"), tree(path="/a/unpushed"), tree(path="/a/ok"))
        self.host("host-b", tree(path="/b/busy"), tree(path="/b/young", lastActivityAt=NOW - 60_000),
                  workers=[working("/b/busy")])
        self.host("host-c", tree(path="/c/1"), workers=[None])
        self.facts = {"/a/dirty": facts(dirty=True), "/a/unpushed": facts(unpushed=True, pr="none")}
        out = self.run_main()
        for line in ("/a/dirty (unsaved changes)", "/a/unpushed (commits not on any remote)",
                     "/b/busy (unreleased worker)", "/b/young (Done for less than 30 minutes)",
                     "/c/1 (worker list unavailable)"):
            self.assertIn("keep " + line, out)
        self.assertEqual(self.removed(), [("host-a", "/a/ok")])

    def test_a_dry_run_removes_nothing(self):
        self.host("local", tree(path="/l/1"))
        self.host("host-a", tree(path="/a/1"))
        self.assertIn("dry-run: clean=2 keep=0", self.run_main("--dry-run"))
        self.assertEqual(self.removed(), [])
        self.assertEqual(list(self.state.iterdir()), [])

    def test_every_host_records_its_stamps_and_visits(self):
        paths = {host: ["/%s/%s" % (host, n) for n in range(8)] for host in ("host-a", "host-b", "host-c")}
        self.host("local")
        for host, cards in paths.items():
            self.host(host, *(tree(path=path) for path in cards))
        self.run_main()
        keys = {"%s\t%s" % (host, path) for host, cards in paths.items() for path in cards}
        for name in ("stamps.json", "board-clean-seen.json"):
            self.assertEqual(set(json.loads((self.state / name).read_text())), keys, name)

    def test_a_host_starts_with_its_longest_unvisited_card_and_forgets_only_its_own_gone_cards(self):
        seen = {"host-a\t/a/1": 9, "host-a\t/a/2": 5, "host-a\t/a/gone": 1, "host-down\t/d/1": 3}
        (self.state / "board-clean-seen.json").write_text(json.dumps(seen))
        self.host("local")
        self.host("host-a", tree(path="/a/1"), tree(path="/a/2"), tree(path="/a/new"))
        self.host("host-down", None)
        order = []
        self.on_probe = lambda host, path: order.append(path)
        self.run_main()
        self.assertEqual(order, ["/a/new", "/a/2", "/a/1"])
        left = json.loads((self.state / "board-clean-seen.json").read_text())
        self.assertEqual(set(left), {"host-a\t/a/1", "host-a\t/a/2", "host-a\t/a/new", "host-down\t/d/1"})

    def test_a_host_cut_by_the_budget_keeps_the_counts_of_the_others(self):
        self.host("local")
        self.host("host-a", tree(path="/a/1"))
        self.host("host-b", tree(path="/b/1"))

        def probe(host, _path):
            if host == "host-a":
                raise clean.OutOfTime()

        self.on_probe = probe
        out = self.run_main()
        self.assertEqual(out.count(clean.BUDGET_LINE), 1)
        self.assertIn("applied: clean=1 keep=0", out)
        self.assertEqual(self.removed(), [("host-b", "/b/1")])


if __name__ == "__main__":
    unittest.main()
