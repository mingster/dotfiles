"""#2449: a PR that needs a secops-finops Verdict gets that verifier beside qa-sdet, once, on an allowed provider."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_2449', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1730 import BIG_CODE, REPO, pr, scan_config  # noqa: E402

MONEY_CODE = [{'path': 'src/payments/charge.py', 'additions': 300, 'deletions': 5}]
HEAD = ('%x' % 7) * 40


def candidates(*rows):
    """A usage-gate pick: the first row is selected, all rows are candidates."""
    rows = [dict(provider=p, model=m, eligible=True, **extra) for p, m, extra in rows]
    return {'selected': rows[0], 'candidates': rows}


# The builder in pr() is claude/sonnet, so antigravity is another family and claude/opus the same family.
OTHER_FAMILY = candidates(('antigravity', 'gemini-4-neon-high', {}), ('claude', 'opus', {}))
GROK_FIRST = candidates(('grok', 'grok-4', {}), ('antigravity', 'gemini-4-neon-high', {}))
SAME_FAMILY_ONLY = candidates(('claude', 'opus', {'same_family_fallback': True}))


def secops_row(number, body=None, files=MONEY_CODE, comments=()):
    row = pr(number, files)
    row['comments'] += list(comments)
    if body is not None:
        row['body'] += '\n' + body
    return row


def run_pass(rows, pick=None, workers=None, state=None, issue=None, dry_run=False, now=None, result=None, **extra):
    """One babysit pass. Returns (start commands, log lines, state)."""
    state = {} if state is None else state
    commands = []

    def start(command):
        commands.append(command)
        return result or fw.BabysitStartResult(0)

    pick_fn = pick or (lambda _role, **_kw: OTHER_FAMILY)
    with tempfile.TemporaryDirectory() as root, patch.object(fw, 'fetch_lint_issue', return_value=issue), \
            patch.object(fw, 'rpc', return_value={'repos': []}), patch.object(fw, 'run_gh', return_value=0), \
            patch.object(fw, 'pr_base_ref', return_value='main'):
        config = scan_config(root)
        config['issue_scan'].update(run='run_x', from_terminal='term_x')
        _notices, lines, _log = fw.babysit_pass(
            config, state, workers or [], dry_run=dry_run, pr_fetch=lambda _r: rows, start_worker=start,
            pick=pick_fn, owner_check=lambda _pr, **_kw: None, now=now, **extra)
    return commands, lines, state


def titles(commands):
    return sorted(cmd[cmd.index('--title') + 1] for cmd in commands)


def secops_titles(commands):
    return [t for t in titles(commands) if t.endswith('secops-finops')]


def arg(command, flag):
    return command[command.index(flag) + 1]


class Dispatch(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_a_money_path_pr_starts_qa_and_secops_together(self):
        commands, lines, _ = run_pass([secops_row(7)])
        self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])
        secops = next(c for c in commands if arg(c, '--title').endswith('secops-finops'))
        brief = Path(arg(secops, '--spec')).read_text(encoding='utf-8')
        self.assertIn('Role: secops-finops', brief)
        self.assertIn('--role secops-finops', brief)
        self.assertIn('head %s' % HEAD, brief)
        self.assertTrue(any(' action=secops ' in line and 'money path src/payments/charge.py' in line for line in lines), lines)

    def test_secops_required_only_in_the_pr_body_does_not_start_secops(self):
        # ship.sh reads the line from linked issues, never from the PR body.
        for text in ('Secops: required', 'SECOPS: REQUIRED'):
            commands, _, _ = run_pass([secops_row(7, body=text, files=BIG_CODE)])
            self.assertEqual(titles(commands), ['#7|qa-sdet'], text)

    def test_the_issue_line_must_match_ship_sh_exactly(self):
        row = secops_row(7, body='Closes #9', files=BIG_CODE)
        for text in ('secops: required', 'Secops: Required', ' Secops: required', 'Secops: required '):
            commands, _, _ = run_pass([row], issue={'body': text})
            self.assertEqual(titles(commands), ['#7|qa-sdet'], text)
        commands, _, _ = run_pass([row], issue={'body': 'a\r\nSecops: required\r\n'})
        self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])

    def test_secops_required_in_a_closing_issue(self):
        row = secops_row(7, body='Closes #9', files=BIG_CODE)
        commands, _, _ = run_pass([row], issue={'body': 'Intro\nSecops: required\n'})
        self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])

    def test_an_ordinary_pr_starts_only_qa(self):
        commands, _, _ = run_pass([secops_row(7, files=BIG_CODE)])
        self.assertEqual(titles(commands), ['#7|qa-sdet'])

    def test_a_closing_issue_without_the_line_starts_only_qa(self):
        row = secops_row(7, body='Closes #9', files=BIG_CODE)
        commands, _, _ = run_pass([row], issue={'body': 'We need Secops: required soon, not a line of its own'})
        self.assertEqual(titles(commands), ['#7|qa-sdet'])

    def test_an_unreadable_closing_issue_starts_no_secops_and_keeps_qa(self):
        row = secops_row(7, body='Closes #9', files=BIG_CODE)
        commands, _, state = run_pass([row], issue=None)
        self.assertEqual(titles(commands), ['#7|qa-sdet'])
        self.assertNotIn('secops_started', state)

    def test_no_secops_before_review_pass_or_green_checks(self):
        no_review = secops_row(7)
        no_review['comments'] = []
        red = secops_row(8)
        red['statusCheckRollup'] = [{'name': 'checks', 'conclusion': 'FAILURE', 'status': 'COMPLETED'}]
        commands, _, _ = run_pass([no_review, red])
        self.assertEqual(secops_titles(commands), [])

    def test_a_dry_run_names_the_start_and_starts_nothing(self):
        commands, lines, _ = run_pass([secops_row(7)], dry_run=True)
        self.assertEqual(commands, [])
        self.assertTrue(any(' action=secops ' in line for line in lines), lines)


class Duplicates(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def verdict(self, text, head=HEAD):
        return {'body': 'Verdict: %s head=%s verifier=ctx_v author=ctx_a agent=antigravity model=gemini role=secops-finops'
                % (text, head)}

    def live(self, title):
        return {'dispatchId': 'ctx_live', 'dispatchStatus': 'in_progress', 'terminalState': 'active',
                'projection': {'outcome': 'in_progress'}, 'task_title': title}

    def test_a_passing_secops_verdict_at_head_starts_no_secops(self):
        for text in ('PASS', 'PASS+NOTES'):
            commands, _, _ = run_pass([secops_row(7, comments=[self.verdict(text)])])
            self.assertEqual(titles(commands), ['#7|qa-sdet'], text)

    def test_a_self_authored_secops_pass_is_ignored_and_still_starts_secops(self):
        own = {'body': 'Verdict: PASS head=%s verifier=alice author=alice agent=antigravity model=gemini role=secops-finops' % HEAD}
        commands, _, _ = run_pass([secops_row(7, comments=[own])])
        self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])
        commands, _, _ = run_pass([secops_row(7, comments=[self.verdict('PASS')])])
        self.assertEqual(secops_titles(commands), [])

    def test_a_malformed_secops_verdict_is_ignored_and_still_starts_secops(self):
        full = 'verifier=ctx_v author=ctx_a agent=antigravity model=gemini role=secops-finops'
        malformed = [
            'Verdict: PASS head=%s role=secops-finops' % HEAD,
            'Verdict: PASS head=%s %s' % (HEAD, full.replace('verifier=ctx_v ', '')),
            'Verdict: PASS head=%s %s' % (HEAD, full.replace('author=ctx_a ', '')),
            'Verdict: PASS head=%s %s' % (HEAD, full.replace('agent=antigravity ', '')),
            'Verdict: PASS head=%s %s' % (HEAD, full.replace(' model=gemini', '')),
        ]
        for body in malformed:
            commands, _, _ = run_pass([secops_row(7, comments=[{'body': body}])])
            self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'], body)

    def test_a_secops_fail_at_head_is_not_started_again(self):
        commands, _, _ = run_pass([secops_row(7, comments=[self.verdict('FAIL')])])
        self.assertEqual(secops_titles(commands), [])

    def test_a_secops_verdict_at_an_old_head_does_not_count(self):
        commands, _, _ = run_pass([secops_row(7, comments=[self.verdict('PASS', head='e' * 40)])])
        self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])

    def test_an_edited_secops_pass_does_not_count(self):
        edited = dict(self.verdict('PASS'), includesCreatedEdit=True)
        commands, _, _ = run_pass([secops_row(7, comments=[edited])])
        self.assertEqual(len(secops_titles(commands)), 1)

    def test_a_qa_verdict_never_stands_in_for_secops(self):
        qa = {'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % HEAD}
        commands, _, _ = run_pass([secops_row(7, comments=[qa])])
        self.assertEqual(titles(commands), ['#7|secops-finops'])

    def test_a_live_secops_worker_is_not_duplicated_and_does_not_hold_qa(self):
        commands, lines, _ = run_pass([secops_row(7)], workers=[self.live('#7|secops-finops')])
        self.assertEqual(titles(commands), ['#7|qa-sdet'])
        self.assertTrue(any('secops-live' in line for line in lines), lines)

    def test_a_live_qa_worker_does_not_hold_secops(self):
        commands, _, _ = run_pass([secops_row(7)], workers=[self.live('#7|qa-sdet')])
        self.assertEqual(titles(commands), ['#7|secops-finops'])

    def test_a_second_pass_at_the_same_head_starts_no_second_secops(self):
        state = {}
        run_pass([secops_row(7)], state=state)
        commands, lines, _ = run_pass([secops_row(7)], state=state)
        self.assertEqual(secops_titles(commands), [])
        self.assertTrue(any('secops-started' in line for line in lines), lines)

    def test_a_new_head_starts_secops_again(self):
        state = {}
        run_pass([secops_row(7)], state=state)
        row = secops_row(7)
        new = 'd' * 40
        row['headRefOid'] = new
        row['comments'] = [{'body': 'Review: PASS head=%s model=opus' % new}]
        commands, _, _ = run_pass([row], state=state)
        self.assertEqual(len(secops_titles(commands)), 1)

    def test_the_two_roles_use_different_startup_lock_titles(self):
        # worker-startup.sh locks "<repo>#<issue>|<role>", so the role in the title keeps the two starts apart.
        commands, _, _ = run_pass([secops_row(7)])
        self.assertEqual(len(set(titles(commands))), 2)


class Providers(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def secops_start(self, pick, state=None):
        commands, lines, _ = run_pass([secops_row(7)], pick=pick, state=state)
        found = [c for c in commands if arg(c, '--title').endswith('secops-finops')]
        return (found[0] if found else None), lines

    def test_the_pick_asks_for_the_secops_role_and_another_family(self):
        asked = []

        def pick(role, **kwargs):
            asked.append((role, kwargs.get('avoid_family')))
            return OTHER_FAMILY

        self.secops_start(pick)
        self.assertIn(('secops-finops', 'claude'), asked)

    def test_grok_is_never_chosen_for_secops(self):
        command, _ = self.secops_start(lambda _role, **_kw: GROK_FIRST)
        self.assertEqual(arg(command, '--agent'), 'antigravity')

    def test_a_copilot_refusal_at_this_head_is_avoided(self):
        offered = candidates(('copilot', 'gpt-5', {}), ('antigravity', 'gemini-4-neon-high', {}))
        state = {'copilot_refused': {REPO: {'7': HEAD}}}
        command, _ = self.secops_start(lambda _role, **_kw: offered, state=state)
        self.assertEqual(arg(command, '--agent'), 'antigravity')

    def test_the_builders_exact_pair_is_never_the_secops_verifier(self):
        offered = candidates(('claude', 'sonnet', {}), ('antigravity', 'gemini-4-neon-high', {}))
        command, _ = self.secops_start(lambda _role, **_kw: offered)
        self.assertEqual(arg(command, '--agent'), 'antigravity')

    def test_same_family_different_model_is_tagged_in_the_brief(self):
        command, _ = self.secops_start(lambda _role, **_kw: SAME_FAMILY_ONLY)
        self.assertEqual((arg(command, '--agent'), arg(command, '--model')), ('claude', 'opus'))
        brief = Path(arg(command, '--spec')).read_text(encoding='utf-8')
        self.assertIn('No other family has quota. Tag the Verdict same-family-different-model.', brief)

    def test_no_pick_skips_secops_and_keeps_going(self):
        commands, lines, _ = run_pass([secops_row(7)], pick=lambda _role, **_kw: {'selected': None, 'candidates': []})
        self.assertEqual(commands, [])
        self.assertTrue(any('secops-no-pick' in line for line in lines), lines)

    def test_a_builder_with_no_recorded_family_still_gets_secops_on_the_default_pick(self):
        row = secops_row(7)
        row['body'] = row['body'].replace('Builder:', 'Built-by:') + '\n## Self-check\nexit 0'
        self.assertNotIn('Builder:', row['body'])
        asked = []

        def pick(role, **kwargs):
            asked.append((role, kwargs))
            return OTHER_FAMILY

        commands, lines, _ = run_pass([row], pick=pick)
        self.assertEqual(secops_titles(commands), ['#7|secops-finops'])
        command = [c for c in commands if c[c.index('--title') + 1].endswith('secops-finops')][0]
        self.assertEqual(arg(command, '--agent'), 'antigravity')
        self.assertNotIn('avoid_family', asked[0][1])
        self.assertFalse(any('secops-unknown-builder-family' in line for line in lines), lines)

    def test_a_builder_with_no_recorded_family_still_never_gets_grok(self):
        row = secops_row(7)
        row['body'] = row['body'].replace('Builder:', 'Built-by:')
        commands, _, _ = run_pass([row], pick=lambda _role, **_kw: GROK_FIRST)
        command = [c for c in commands if c[c.index('--title') + 1].endswith('secops-finops')][0]
        self.assertEqual(arg(command, '--agent'), 'antigravity')

    def test_a_deferred_start_is_retried_not_marked_started(self):
        commands, _, state = run_pass([secops_row(7)], result=fw.BabysitStartResult(4, 'worker-placement: refused'))
        self.assertEqual(len(secops_titles(commands)), 1)
        self.assertNotIn('secops_started', state)

    def test_a_copilot_start_failure_marks_the_head_and_parks_nothing(self):
        offered = candidates(('copilot', 'gpt-5', {}), ('antigravity', 'gemini-4-neon-high', {}))
        commands, lines, state = run_pass([secops_row(7)], pick=lambda _role, **_kw: offered,
                                          result=fw.BabysitStartResult(1, 'copilot refused'))
        self.assertEqual(len(secops_titles(commands)), 1)
        self.assertEqual(state['copilot_refused'], {REPO: {'7': HEAD}})
        self.assertEqual([k for k in state.get('parked', {}) if k.startswith('secops|')], [])
        self.assertTrue(any('secops-copilot-fallback' in line for line in lines), lines)

    def test_the_brief_is_a_verify_brief_so_startup_never_claims_the_pr_number_as_an_issue(self):
        command, _ = self.secops_start(lambda _role, **_kw: OTHER_FAMILY)
        brief = Path(arg(command, '--spec')).read_text(encoding='utf-8')
        self.assertIn('\nType: verify\n', brief)
        self.assertIn('\nRefs %s#7\n' % REPO, brief)


class StartGuards(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_a_pr_closed_since_the_list_was_read_gets_no_secops(self):
        commands, lines, _ = run_pass([secops_row(7)], pr_state_fetch=lambda _repo: [])
        self.assertEqual(secops_titles(commands), [])
        self.assertTrue(any('not-open' in line for line in lines), lines)

    def test_a_secops_worker_in_another_run_blocks_the_start(self):
        other = [{'title': '#7|secops-finops', 'status': 'working', 'terminal': 't1'}]
        commands, lines, _ = run_pass([secops_row(7)], sibling_fetch=lambda _config: other)
        self.assertEqual(secops_titles(commands), [])
        self.assertTrue(any('secops-live-other-run' in line for line in lines), lines)

    def test_an_unreadable_sibling_list_blocks_the_start(self):
        commands, lines, _ = run_pass([secops_row(7)], sibling_fetch=lambda _config: (_ for _ in ()).throw(OSError('x')))
        self.assertEqual(secops_titles(commands), [])
        self.assertTrue(any('secops-live-other-run' in line for line in lines), lines)

    def test_secops_starts_in_one_pass_stop_at_the_pass_cap(self):
        rows = [secops_row(n) for n in range(7, 12)]
        commands, lines, _ = run_pass(rows)
        self.assertLessEqual(len(commands), fw.BABYSIT_PASS_CAP)
        self.assertTrue(any(line.endswith('action=skip cap') for line in lines), lines)

    def test_qa_and_secops_share_one_per_pass_cap(self):
        with patch.object(fw, 'babysit_cap', return_value=1):
            commands, _, state = run_pass([secops_row(7)])
            self.assertEqual(len(commands), 1)
            commands, _, _ = run_pass([secops_row(7)], dry_run=True)
            self.assertEqual(commands, [])
        with patch.object(fw, 'babysit_cap', return_value=2):
            commands, _, _ = run_pass([secops_row(7)])
            self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])


class Rearm(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_a_started_secops_with_no_verdict_and_no_live_worker_starts_again_after_the_wait(self):
        now = 1_700_000_000.0
        state = {'secops_started': {'%s#7' % REPO: {'head': HEAD, 'at': now - fw.SECOPS_REARM_SECONDS - 1}}}
        commands, _, _ = run_pass([secops_row(7)], state=state, now=now)
        self.assertEqual(len(secops_titles(commands)), 1)

    def test_a_just_started_secops_waits(self):
        now = 1_700_000_000.0
        state = {'secops_started': {'%s#7' % REPO: {'head': HEAD, 'at': now - 60}}}
        commands, _, _ = run_pass([secops_row(7)], state=state, now=now)
        self.assertEqual(secops_titles(commands), [])


class MoneyPathEdges(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_a_money_path_renamed_away_still_needs_secops(self):
        moved = [{'path': 'src/archive/charge.py', 'previous_filename': 'src/payments/charge.py',
                  'additions': 300, 'deletions': 5}]
        commands, lines, _ = run_pass([secops_row(7, files=moved)])
        self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])
        self.assertTrue(any('money path src/payments/charge.py' in line for line in lines), lines)

    def test_an_unreadable_money_definition_fails_closed_and_says_so(self):
        with patch.object(fw, 'money_path_regex', return_value=None), \
                patch.object(fw, 'log_fleet_watch') as logged:
            commands, _, _ = run_pass([secops_row(7, files=BIG_CODE)])
        self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])
        self.assertTrue(any('cannot read the money path pattern' in str(c) for c in logged.call_args_list))

    def test_a_definition_file_with_invalid_utf8_reads_as_none_and_secops_still_starts(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / 'money-paths.sh'
            bad.write_bytes(b"REVIEW_MODEL_MONEY='pay\xff\xfe'\n")
            with patch.object(fw, '_MONEY_PATHS_FILE', bad), patch.object(fw, 'log_fleet_watch') as logged:
                self.assertIsNone(fw.money_path_regex())
                commands, _, _ = run_pass([secops_row(7, files=BIG_CODE)])
            self.assertEqual(titles(commands), ['#7|qa-sdet', '#7|secops-finops'])
            self.assertTrue(any('cannot read the money path pattern' in str(c) for c in logged.call_args_list))

    def test_a_missing_or_broken_definition_file_reads_as_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / 'money-paths.sh'
            for text in (None, "REVIEW_MODEL_MONEY='('\n", '# nothing\n'):
                if text is not None:
                    bad.write_text(text)
                with patch.object(fw, '_MONEY_PATHS_FILE', bad):
                    self.assertIsNone(fw.money_path_regex(), text)


class SameRulesAsShip(unittest.TestCase):
    def test_the_money_pattern_is_the_one_ship_sh_sources(self):
        lib = Path(__file__).parent.parent / 'lib' / 'money-paths.sh'
        out = subprocess.run(['bash', '-c', '. "$1"; printf %s "$REVIEW_MODEL_MONEY"', 'x', str(lib)],
                             capture_output=True, text=True, check=True).stdout
        self.assertEqual(fw.money_path_regex().pattern, out)
        ship = (Path(__file__).parent.parent / 'ship.sh').read_text(encoding='utf-8')
        self.assertIn('lib/money-paths.sh', ship)

    def test_money_paths_match_as_ship_sh_does(self):
        pattern = fw.money_path_regex()
        for path in ('src/payments/a.py', 'billing/x.ts', 'a/Stripe/b', 'wallet.py', 'lib/ledger/x'):
            self.assertTrue(pattern.search(path), path)
        for path in ('script/fleet-watch.py', 'docs/notes.md'):
            self.assertFalse(pattern.search(path), path)


if __name__ == '__main__':
    unittest.main()
