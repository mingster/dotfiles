"""Family pick, sticky verifier, role preamble, and the builder finish bounce."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()  # before any test sets HOME

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('fleet_watch_routing', ROOT / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

HEAD = 'a' * 40
NEW = 'b' * 40
REPO = 'o/r'


def _load(name):
    path = ROOT / name
    mod_spec = importlib.util.spec_from_file_location(name.replace('.py', '').replace('-', '_'), path)
    module = importlib.util.module_from_spec(mod_spec)
    mod_spec.loader.exec_module(module)
    return module


preamble = _load('worker-preamble.py')
gate = _load('pr-body-gate.py')


class GrokVerifierPick(unittest.TestCase):
    """dotfiles #1097, #3055: the verifier pick comes from the real usage gate; Grok is omitted so a Claude-built PR gets Antigravity."""

    def pick(self, avoid_family, avoid):
        with tempfile.TemporaryDirectory() as tmp:
            presets = Path(tmp) / 'presets.json'
            presets.write_text(json.dumps({'roles': {'qa-sdet': {'tier': 'strong', 'chain': [
                {'provider': 'claude', 'model': 'opus', 'effort': 'high'},
                {'provider': 'antigravity', 'model': 'gemini-4-neon-high'},
                {'provider': 'cursor', 'model': 'grok-4.7-high'},
            ]}}}))
            orca = Path(tmp) / 'orca'
            orca.write_text('#!/bin/sh\nif [ "$2" = run-list ]; then echo \'{"ok":true,"result":{"runs":[{"id":"r1"}]}}\'; '
                            'else echo \'{"ok":true,"result":{"workers":[]}}\'; fi\n')
            orca.chmod(0o755)
            config = json.loads((ROOT / 'usage-gate.config.json').read_text())
            config.pop('pauses', None)  # the committed grok pause is date bound; this case tests family routing
            (Path(tmp) / 'usage-gate.config.json').write_text(json.dumps(config))
            env = dict(os.environ, HOME=tmp, USAGE_GATE_PRESETS=str(presets), USAGE_GATE_STATE=tmp + '/state',
                       USAGE_GATE_ORCA=str(orca), USAGE_GATE_CONFIG=tmp + '/usage-gate.config.json')
            env.pop('USAGE_GATE_CLI', None)
            env['FLEET_PULL_CONFIG'] = tmp + '/no-pull.json'
            with unittest.mock.patch.dict(os.environ, env):
                data = fw.pick_role('qa-sdet', avoid_family=avoid_family)
        return fw.choose_pick(data, avoid=avoid)

    def test_claude_built_pr_gets_antigravity_verifier_never_grok(self):
        self.assertEqual(self.pick('claude', ('claude', 'sonnet')), ('antigravity', 'gemini-4-neon-high', ''))

    def test_grok_built_pr_never_gets_a_grok_verifier(self):
        chosen = self.pick('grok', ('grok', 'grok-4.7'))
        self.assertNotEqual(chosen and chosen[0], 'grok')

    def test_a_grok_agent_is_the_grok_family(self):
        self.assertEqual(fw._avoid_family(('grok', 'grok-4.7')), 'grok')


class BatchVerifier(unittest.TestCase):
    """dotfiles #1082: a verifier start skips a PR that a live batch verifier lists."""

    def worker(self, title):
        return {'dispatchId': 'ctx_v', 'terminal': 'term_v', 'workerState': 'ready',
                'dispatchStatus': 'dispatched', 'terminalState': 'active',
                'projection': {'role': 'worker', 'liveness': {'verdict': 'live'}},
                '_task_title': title}

    def test_every_pr_in_a_batch_title_has_a_live_verifier(self):
        workers = [self.worker('qa-sdet - verify PRs #8107, #8109 and o/r#8111')]
        for number in (8107, 8109, 8111):
            with self.subTest(number=number):
                self.assertTrue(fw.live_verifier_for_pr({'number': number}, workers))
        self.assertFalse(fw.live_verifier_for_pr({'number': 8110}, workers))

    def test_single_pr_title_still_matches_only_that_pr(self):
        workers = [self.worker('qa-sdet - verify PR #7')]
        self.assertTrue(fw.live_verifier_for_pr({'number': 7}, workers))
        self.assertFalse(fw.live_verifier_for_pr({'number': 8}, workers))


class FamilyCli(unittest.TestCase):
    def test_family_command_prints_the_shared_map(self):
        out = subprocess.run(
            [sys.executable, str(ROOT / 'usage-gate.py'), 'family', '--agent', 'cursor', '--model', 'grok-4.7-high'],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout.strip(), 'grok')
        unknown = subprocess.run(
            [sys.executable, str(ROOT / 'usage-gate.py'), 'family', '--agent', 'no-such-agent', '--model', 'no-such-model'],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(unknown.stdout.strip(), 'unknown')

    def test_family_maps_model_by_prefix_regardless_of_agent(self):
        ug = _load('usage-gate.py')
        cases = [
            ('fullstack-dev', 'gemini-4-neon', 'gemini'),
            ('antigravity', 'gemini-4-neon-medium', 'gemini'),
            ('fullstack-dev', 'claude-sonnet-5-5-medium', 'claude'),
            ('no-such-agent', 'sonnet', 'claude'),
            ('no-such-agent', 'opus', 'claude'),
            ('no-such-agent', 'fable', 'claude'),
            ('fullstack-dev', 'grok-4.7-high', 'grok'),
            ('cursor', 'grok-4.7-high', 'grok'),
        ]
        for agent, model, expected in cases:
            with self.subTest(agent=agent, model=model):
                self.assertEqual(ug.model_family(agent, model), expected)
                proc = subprocess.run(
                    [sys.executable, str(ROOT / 'usage-gate.py'), 'family', '--agent', agent, '--model', model],
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(proc.stdout.strip(), expected)


class RoutingPick(unittest.TestCase):
    def test_pick_never_returns_codex(self):
        # Deliberate refuse (#1074): the routing pick never returns Codex or ChatGPT.
        ug = _load('usage-gate.py')
        presets = ROOT.parent / '.orca' / 'presets.json'

        def allowed(*_args, **_kwargs):
            return {"verdict": "allowed", "ceiling": 95, "weekly_used": 10,
                    "reserve": 0, "resets_at": 2_000_000_000}

        with unittest.mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": str(presets)}), \
                unittest.mock.patch.object(ug, "run", side_effect=allowed), \
                unittest.mock.patch.object(ug, "antigravity_models", return_value=None):
            roles = ug.load_presets()["roles"]
            self.assertGreater(len(roles), 0)
            for role in roles:
                with self.subTest(role=role):
                    result = ug.pick(role, None, None, None, None)
                    selected = result["selected"]
                    self.assertIsNotNone(selected, role)
                    chosen = f"{selected['provider']} {selected['model']}".lower()
                    self.assertNotIn("codex", chosen)
                    self.assertNotIn("chatgpt", chosen)
                    for candidate in result["candidates"]:
                        text = f"{candidate['provider']} {candidate['model']}".lower()
                        self.assertNotIn("codex", text)
                        self.assertNotIn("chatgpt", text)


class ChoosePick(unittest.TestCase):
    def test_skips_the_same_family(self):
        data = {
            'selected': {'provider': 'claude', 'model': 'sonnet', 'eligible': True},
            'candidates': [{'provider': 'cursor', 'model': 'grok-4.7-high', 'eligible': True}],
        }
        self.assertEqual(
            fw.choose_pick(data, avoid=('claude', 'opus')),
            ('cursor', 'grok-4.7-high', ''),
        )

    def test_fallback_is_a_different_claude_model(self):
        data = {
            'selected': {'provider': 'claude', 'model': 'opus', 'eligible': False, 'same_family_fallback': True},
            'candidates': [
                {'provider': 'claude', 'model': 'opus', 'eligible': False, 'same_family_fallback': True},
                {'provider': 'claude', 'model': 'sonnet', 'eligible': False, 'same_family_fallback': True},
            ],
        }
        self.assertEqual(
            fw.choose_pick(data, avoid=('claude', 'opus')),
            ('claude', 'sonnet', 'same-family-different-model'),
        )

    def test_choose_pick_follows_the_gate_order_for_broad_and_sensitive_builders(self):
        # #2509: usage-gate.py pick owns the order (Claude Opus, Antigravity, Grok); choose_pick only walks it
        def gate(*blocked, sensitive=False):
            chain = ([('claude', 'opus'), ('antigravity', 'gemini-4-neon-high')] if sensitive else
                     [('claude', 'opus'), ('antigravity', 'gemini-4-neon-medium'), ('grok', 'grok-4.7')])
            candidates = [{'provider': p, 'model': m, 'eligible': p not in blocked,
                           'verdict': 'blocked' if p in blocked else 'allowed'} for p, m in chain]
            return {'selected': next((c for c in candidates if c['eligible']), None), 'candidates': candidates}

        self.assertEqual(fw.choose_pick(gate()), ('claude', 'opus', ''))
        self.assertEqual(fw.choose_pick(gate('claude')), ('antigravity', 'gemini-4-neon-medium', ''))
        self.assertEqual(fw.choose_pick(gate('claude', 'antigravity')), ('grok', 'grok-4.7', ''))
        self.assertIsNone(fw.choose_pick(gate('claude', 'antigravity', 'grok')))
        self.assertEqual(fw.choose_pick(gate('claude', sensitive=True)), ('antigravity', 'gemini-4-neon-high', ''))
        self.assertIsNone(fw.choose_pick(gate('claude', 'antigravity', sensitive=True)))

    def test_6_a_fallback_candidate_that_is_the_builder_full_id_is_never_returned(self):
        # #2499 Fix round 1 test 6: claude-fable-5-2 is fable, so the gate's fable candidate is skipped for opus
        data = {'candidates': [
            {'provider': 'claude', 'model': 'fable', 'verdict': 'allowed', 'eligible': False, 'same_family_fallback': True},
            {'provider': 'claude', 'model': 'opus', 'verdict': 'allowed', 'eligible': False, 'same_family_fallback': True}]}
        self.assertEqual(fw.choose_pick(data, avoid=('claude', 'claude-fable-5-2')),
                         ('claude', 'opus', 'same-family-different-model'))

    def test_a_fable_builder_is_claude_family_and_the_fallback_is_a_different_claude_model(self):
        data = {'selected': {'provider': 'claude', 'model': 'fable', 'eligible': True},
                'candidates': [{'provider': 'cursor', 'model': 'grok-4.7-high', 'eligible': True}]}
        self.assertEqual(fw.choose_pick(data, avoid=('claude', 'fable')), ('cursor', 'grok-4.7-high', ''))
        # another family refused: the same-family loop offers opus, never the fable builder pair
        self.assertEqual(
            fw.choose_pick({'candidates': [{'provider': 'claude', 'model': 'fable', 'verdict': 'allowed', 'eligible': False}]},
                           avoid=('claude', 'fable'), avoid_providers=('cursor',)),
            ('claude', 'opus', 'same-family-different-model'),
        )
        self.assertEqual(
            fw.choose_pick({'candidates': [{'provider': 'claude', 'model': 'sonnet', 'verdict': 'allowed', 'eligible': False}]},
                           avoid=('claude', 'opus'), avoid_providers=('cursor',)),
            ('claude', 'fable', 'same-family-different-model'),
        )

    def test_exact_pair_never_wins(self):
        data = {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True, 'same_family_fallback': True}}
        self.assertIsNone(fw.choose_pick(data, avoid=('claude', 'opus')))

    def test_pick_role_passes_avoid_family(self):
        seen = []

        def run(command, **_kwargs):
            seen.append(command)
            class Proc:
                returncode = 0
                stdout = '{"selected": null, "candidates": []}'
                stderr = ''
            return Proc()

        fw.pick_role('qa-sdet', run=run, avoid_family='claude')
        self.assertIn('--avoid-family', seen[0])
        self.assertIn('claude', seen[0])
        self.assertIn('--auto', seen[0])


class BodyGate(unittest.TestCase):
    def test_unchecked_and_missing_self_check(self):
        self.assertEqual(gate.finish_block_reason('## Acceptance\n- [ ] open\n'), 'unchecked Acceptance items')
        self.assertEqual(
            gate.finish_block_reason('## Acceptance\n- [x] done\n'),
            'PR body needs ## Verification (or ## Self-check) with a command and its output',
        )
        self.assertIsNone(gate.finish_block_reason(
            '## Acceptance\n- [x] done\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=sonnet\n'
        ))

    def test_unlinked_acceptance_issue_and_issue_arg(self):
        body = (
            '## Acceptance\n#42 acceptance:\n- [x] done\n\n'
            '## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=sonnet\n'
        )
        self.assertEqual(gate.finish_block_reason(body), 'PR body needs Closes #42 or Refs #42')
        self.assertIsNone(gate.finish_block_reason('Closes #42\n\n' + body))
        self.assertIsNone(gate.finish_block_reason('Refs o/r#42\n\n' + body))
        plain = '## Acceptance\n- [x] done\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=sonnet\n'
        self.assertEqual(gate.finish_block_reason(plain, issue=42), 'PR body needs Closes #42 or Refs #42')
        self.assertIsNone(gate.finish_block_reason('Fixes #42\n\n' + plain, issue=42))


class Preamble(unittest.TestCase):
    def test_resolved_paths_are_in_the_block(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / 'home'
            for rel in (
                '.agents/skills/poteto-mode/worker.md',
                '.agents/skills/poteto-mode/SKILL.md',
                '.agents/skills/orca-adapter/ORCA-ADAPTER.md',
                '.claude/agents/qa-sdet.md',
                '.claude/agents/fullstack-dev.md',
            ):
                path = home / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('x\n', encoding='utf-8')
            text = preamble.prepend('Refs o/r#1\n', 'qa-sdet', home=str(home), dotfiles=str(home))
            poteto, adapter, role_file = preamble.paths('qa-sdet', home=str(home), dotfiles=str(home))
            for path in (poteto, adapter, role_file):
                self.assertTrue(os.path.isfile(path), path)
                self.assertIn(path, text)
            self.assertLess(text.find('poteto-mode/SKILL.md'), text.find('Refs o/r#1'))
            self.assertEqual(preamble.prepend(text, 'qa-sdet', home=str(home)), text)

    def test_every_brief_carries_both_pr_body_checks_once(self):
        # #3016: only Claude has a hook for these, so the brief must name them, even one that already lists the paths.
        listed = 'Read:\n- /x/poteto-mode/SKILL.md\n- /x/ORCA-ADAPTER.md\n\nRefs o/r#1\n'
        with tempfile.TemporaryDirectory() as home:
            for rel in ('poteto-mode/worker.md', 'poteto-mode/SKILL.md', 'orca-adapter/ORCA-ADAPTER.md'):
                path = Path(home) / '.agents/skills' / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('x\n', encoding='utf-8')
            for brief in ('Refs o/r#1\n', listed):
                text = preamble.prepend(brief, 'fullstack-dev', home=home, dotfiles=home)
                self.assertIn('Refs o/r#1\n', text)
                for command in ('bash ~/dotfiles/script/check-pr-body.sh', 'bash bin/check-pr-body.sh <body file>'):
                    self.assertEqual(text.count(command), 1, command)
                self.assertEqual(preamble.prepend(text, 'fullstack-dev', home=home, dotfiles=home), text)

    def test_every_brief_builder_names_the_three_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / 'home'
            root = Path(tmp) / 'repo'
            root.mkdir()
            for rel in (
                '.agents/skills/poteto-mode/worker.md',
                '.agents/skills/poteto-mode/SKILL.md',
                '.agents/skills/orca-adapter/ORCA-ADAPTER.md',
                '.claude/agents/qa-sdet.md',
                '.claude/agents/fullstack-dev.md',
                '.claude/agents/architect-pm.md',
            ):
                path = home / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('x\n', encoding='utf-8')
            config = {
                'issue_scan': {
                    'run': 'run_x', 'from_terminal': 'term_c',
                    'repo_roots': {REPO: str(root)}, 'role': 'fullstack-dev',
                },
            }
            issue = {'number': 4, 'body': 'do the thing'}
            pr = {'number': 4, 'headRefOid': HEAD, 'comments': [{'body': 'Checks: FAIL head=%s\nbroke' % HEAD}]}
            env = {'HOME': str(home), 'DOTFILES': str(home)}
            with unittest.mock.patch.dict(os.environ, env):
                commands = [
                    fw.build_issue_start_command(config, REPO, issue),
                    fw.build_rework_start_command(config, REPO, pr),
                    fw.build_backlog_sweep_command(config, REPO, 'claude', 'opus'),
                    fw.build_babysit_command(
                        config, REPO, {'number': 4, 'headRefOid': HEAD}, 'verifier',
                        'cursor', 'grok-4.7-high', ('claude', 'opus'), 'same-family-different-model',
                    ),
                ]
                for command in commands:
                    text = Path(command[command.index('--spec') + 1]).read_text(encoding='utf-8')
                    self.assertIn('poteto-mode/SKILL.md', text)
                    self.assertIn('ORCA-ADAPTER.md', text)
                    self.assertRegex(text, r'(fullstack-dev|qa-sdet|architect-pm)\.md')
            verifier = Path(commands[-1][commands[-1].index('--spec') + 1]).read_text(encoding='utf-8')
            self.assertIn('same-family-different-model', verifier)


class Sticky(unittest.TestCase):
    def pr(self, head=NEW, mergeable='MERGEABLE', review='PASS'):
        comments = []
        if review:
            comments.append({'body': 'Review: %s head=%s' % (review, head)})
        return {
            'number': 7, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head, 'headRefName': 'b',
            'statusCheckRollup': [{'name': 'checks', 'conclusion': 'SUCCESS', 'status': 'COMPLETED'}],
            'comments': comments, 'labels': [], 'mergeable': mergeable,
            'body': '## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=opus',
        }

    def worker(self):
        return {
            'dispatchId': 'ctx_v', 'terminal': 'term_v',
            'workerState': 'ready', 'dispatchStatus': 'dispatched', 'terminalState': 'active',
            'projection': {
                'role': 'worker', 'outcome': 'in_progress',
                'liveness': {'verdict': 'live'},
                'stage': {'worker': 'ready', 'dispatch': 'dispatched'},
            },
            '_task_title': 'qa-sdet - verify PR #7',
        }

    def run_pass(self, pr, state, now, last, mergeable_worker=True):
        notes = []
        released = []
        starts = []
        with tempfile.TemporaryDirectory() as root:
            config = {
                'issue_scan': {'run': 'run_live', 'from_terminal': 'term_live', 'repo_roots': {REPO: root}},
                'babysit': {'repos': [REPO], 'startup': '/bin/true'},
            }
            fw.babysit_pass(
                config, state, [self.worker()] if mergeable_worker else [],
                pr_fetch=lambda _repo: [pr],
                start_worker=lambda command: starts.append(command) or 0,
                pick=lambda role, avoid_family=None: {
                    'selected': {'provider': 'cursor', 'model': 'grok-4.7-high', 'eligible': True},
                },
                owner_check=lambda _pr: None,
                release_worker=lambda row: released.append(row['dispatchId']) or 'closed',
                notify_worker=lambda terminal, text: notes.append((terminal, text)),
                now=now,
                term_times={'term_v': last} if last is not None else {},
            )
        return notes, released, starts

    def test_new_head_stays_with_the_live_verifier(self):
        now = 1_700_000_000
        state = {'verifier_head': {REPO: {'7': HEAD}}}
        notes, released, starts = self.run_pass(self.pr(), state, now, now - 10)
        self.assertEqual(starts, [])
        self.assertEqual(released, [])
        self.assertEqual(notes[0][0], 'term_v')
        self.assertIn(NEW, notes[0][1])

    def test_idle_verifier_is_released(self):
        now = 1_700_000_000
        state = {'verifier_head': {REPO: {'7': HEAD}}}
        notes, released, starts = self.run_pass(self.pr(), state, now, now - 3601)
        self.assertEqual(starts, [])
        self.assertEqual(notes, [])
        self.assertEqual(released, ['ctx_v'])

    def test_red_head_releases_an_idle_verifier_without_a_new_brief(self):
        now = 1_700_000_000
        state = {'verifier_head': {REPO: {'7': HEAD}}}
        _notes, released, starts = self.run_pass(self.pr(HEAD, 'CONFLICTING'), state, now, now - 3601)
        self.assertEqual(starts, [])
        self.assertEqual(released, ['ctx_v'])

    def test_missing_timestamp_does_not_release(self):
        now = 1_700_000_000
        state = {'verifier_head': {REPO: {'7': HEAD}}}
        notes, released, starts = self.run_pass(self.pr(), state, now, None)
        self.assertEqual(released, [])
        self.assertEqual(starts, [])
        self.assertIn(NEW, notes[0][1])

    def test_merged_or_closed_releases_the_live_verifier(self):
        now = 1_700_000_000
        rows = [
            ('MERGED', {'mergedAt': '2026-11-13T20:01:52Z'}),
            ('CLOSED', {'closedAt': '2026-11-13T20:01:52Z'}),
            ('OPEN', {'mergedAt': '2026-11-13T20:01:52Z'}),
        ]
        for state_name, extra in rows:
            pr = self.pr()
            pr['state'] = state_name
            pr.update(extra)
            notes, released, starts = self.run_pass(pr, {}, now, now)
            self.assertEqual(starts, [], state_name)
            self.assertEqual(released, ['ctx_v'], state_name)
            self.assertEqual(notes, [], state_name)

    def test_closed_list_releases_a_verifier_the_open_list_omits(self):
        now = 1_700_000_000
        merged = self.pr()
        merged['state'] = 'MERGED'
        merged['mergedAt'] = '2026-11-13T20:01:52Z'
        released = []
        starts = []
        with tempfile.TemporaryDirectory() as root:
            config = {
                'issue_scan': {'run': 'run_live', 'from_terminal': 'term_live', 'repo_roots': {REPO: root}},
                'babysit': {'repos': [REPO], 'startup': '/bin/true'},
            }
            fw.babysit_pass(
                config, {}, [self.worker()],
                pr_fetch=lambda _repo: [],
                closed_fetch=lambda _repo: [merged],
                start_worker=lambda command: starts.append(command) or 0,
                pick=lambda role, avoid_family=None: {
                    'selected': {'provider': 'cursor', 'model': 'grok-4.7-high', 'eligible': True},
                },
                owner_check=lambda _pr: None,
                release_worker=lambda row: released.append(row['dispatchId']) or 'closed',
                notify_worker=lambda _terminal, _text: None,
                now=now,
                term_times={'term_v': now},
            )
        self.assertEqual(starts, [])
        self.assertEqual(released, ['ctx_v'])

    def test_unknown_builder_family_stops_without_dispatching_verifier(self):
        now = 1_700_000_000
        sc = '## Self-check\n$ bash script/checks-local.sh\nexit 0\n'
        for body in (sc + 'Builder: agent=fullstack-dev model=mystery-1', 'Why\n\n' + sc + 'No builder line here.\n'):
            with self.subTest(body=body), tempfile.TemporaryDirectory() as root:
                pr = self.pr()
                pr['body'] = body
                starts = []
                picks = []
                config = {
                    'issue_scan': {'run': 'run_live', 'from_terminal': 'term_live', 'repo_roots': {REPO: root}},
                    'babysit': {'repos': [REPO], 'startup': '/bin/true'},
                }
                _notices, lines, log = fw.babysit_pass(
                    config, {}, [],
                    pr_fetch=lambda _repo, row=pr: [row],
                    start_worker=lambda command: starts.append(command) or 0,
                    pick=lambda role, avoid_family=None: picks.append((role, avoid_family)) or {
                        'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True},
                    },
                    owner_check=lambda _pr: None,
                    now=now,
                )
                self.assertEqual(starts, [])
                self.assertEqual(picks, [])
                self.assertTrue(any('action=skip unknown-builder-family' in line for line in lines), lines)
                self.assertIn('unknown_builder=7', log)

    def test_verifier_waits_for_review_pass_and_review_fail_sends_back_with_no_verifier(self):
        now = 1_700_000_000
        with tempfile.TemporaryDirectory() as root:
            config = {
                'issue_scan': {'run': 'run_live', 'from_terminal': 'term_live', 'repo_roots': {REPO: root}},
                'babysit': {'repos': [REPO], 'startup': '/bin/true'},
            }
            for review_status, expected_skip in ((None, 'pending'), ('FAIL', 'needs-fix')):
                with self.subTest(review=review_status):
                    starts = []
                    _notices, lines, _log = fw.babysit_pass(
                        config, {}, [],
                        pr_fetch=lambda _repo, rs=review_status: [self.pr(review=rs)],
                        runner_fetch=lambda _repo: {'runners': [
                            {'status': 'online', 'labels': [{'name': 'review'}]},
                        ]},
                        start_worker=lambda command: starts.append(command) or 0,
                        pick=lambda _role, avoid_family=None: {
                            'selected': {'provider': 'cursor', 'model': 'grok-4.7-high', 'eligible': True},
                        },
                        owner_check=lambda _pr: None,
                        now=now,
                    )
                    self.assertEqual(starts, [])
                    self.assertTrue(any(('action=skip %s' % expected_skip) in line for line in lines), lines)
            starts = []
            _notices, lines, _log = fw.babysit_pass(
                config, {}, [],
                pr_fetch=lambda _repo: [self.pr(review='PASS')],
                start_worker=lambda command: starts.append(command) or 0,
                pick=lambda _role, avoid_family=None: {
                    'selected': {'provider': 'cursor', 'model': 'grok-4.7-high', 'eligible': True},
                },
                owner_check=lambda _pr: None,
                now=now,
            )
            self.assertEqual(len(starts), 1)
            self.assertTrue(any('action=verifier' in line for line in lines), lines)

    def test_verifier_requires_same_head_unedited_review_pass_and_skips_status_context_review_fail(self):
        now = 1_700_000_000
        with tempfile.TemporaryDirectory() as root:
            config = {
                'issue_scan': {'run': 'run_live', 'from_terminal': 'term_live', 'repo_roots': {REPO: root}},
                'babysit': {'repos': [REPO], 'startup': '/bin/true'},
            }
            stale_pr = self.pr(head=NEW, review=None)
            stale_pr['comments'] = [{'body': 'Review: PASS head=%s' % HEAD}]
            edited_pr = self.pr(head=NEW, review=None)
            edited_pr['comments'] = [{'body': 'Review: PASS head=%s' % NEW, 'includesCreatedEdit': True}]
            status_fail_pr = self.pr(head=NEW, review=None)
            status_fail_pr['statusCheckRollup'].append({'context': 'review', 'state': 'FAILURE'})
            for case_name, row, expected_skip in (
                ('stale-head-review-pass', stale_pr, 'pending'),
                ('edited-review-pass', edited_pr, 'pending'),
                ('status-context-review-fail', status_fail_pr, 'needs-fix'),
            ):
                with self.subTest(case=case_name):
                    starts = []
                    _notices, lines, _log = fw.babysit_pass(
                        config, {}, [],
                        pr_fetch=lambda _repo, r=row: [r],
                        runner_fetch=lambda _repo: {'total_count': 0, 'runners': []},
                        start_worker=lambda command: starts.append(command) or 0,
                        pick=lambda _role, avoid_family=None: {
                            'selected': {'provider': 'cursor', 'model': 'grok-4.7-high', 'eligible': True},
                        },
                        owner_check=lambda _pr: None,
                        now=now,
                    )
                    self.assertEqual(starts, [], case_name)
                    self.assertTrue(any(('action=skip %s' % expected_skip) in line for line in lines), lines)

    def review_gate_pass(self, runners):
        """One babysit pass on a green PR with no Review receipt; returns (starts, lines, log, fetches)."""
        fetches = []

        def runner_fetch(repo):
            fetches.append(repo)
            if isinstance(runners, Exception):
                raise runners
            return runners

        starts = []
        with tempfile.TemporaryDirectory() as root:
            config = {
                'issue_scan': {'run': 'run_live', 'from_terminal': 'term_live', 'repo_roots': {REPO: root}},
                'babysit': {'repos': [REPO], 'startup': '/bin/true'},
            }
            _notices, lines, log = fw.babysit_pass(
                config, {}, [],
                pr_fetch=lambda _repo: [self.pr(review=None), dict(self.pr(review=None), number=8)],
                start_worker=lambda command: starts.append(command) or 0,
                pick=lambda _role, avoid_family=None: {
                    'selected': {'provider': 'cursor', 'model': 'grok-4.7-high', 'eligible': True},
                },
                owner_check=lambda _pr: None,
                runner_fetch=runner_fetch,
                now=1_700_000_000,
            )
        return starts, lines, log, fetches

    def test_repo_with_no_online_review_runner_falls_back_to_green_checks(self):
        offline = {'total_count': 1, 'runners': [
            {'status': 'offline', 'labels': [{'name': 'self-hosted'}, {'name': 'review'}]},
            {'status': 'online', 'labels': [{'name': 'self-hosted'}, {'name': 'build'}]},
        ]}
        for runners in ({'total_count': 0, 'runners': []}, offline):
            with self.subTest(runners=runners):
                starts, lines, log, fetches = self.review_gate_pass(runners)
                self.assertTrue(starts, lines)
                self.assertTrue(any('action=verifier' in line for line in lines), lines)
                self.assertEqual(log.count('review_gate_no_runner_%s' % REPO), 1, log)
                self.assertEqual(fetches, [REPO])

    def test_repo_with_online_review_runner_still_waits_for_review_pass(self):
        runners = {'total_count': 1, 'runners': [
            {'status': 'online', 'labels': [{'name': 'self-hosted'}, {'name': 'review'}]},
        ]}
        starts, lines, log, _fetches = self.review_gate_pass(runners)
        self.assertEqual(starts, [])
        self.assertTrue(any('action=skip pending' in line for line in lines), lines)
        self.assertNotIn('review_gate_no_runner', str(log))

    def test_runner_api_error_keeps_waiting_and_logs_it(self):
        for runners in (RuntimeError('boom'), None):
            with self.subTest(runners=runners):
                starts, lines, log, _fetches = self.review_gate_pass(runners)
                self.assertEqual(starts, [])
                self.assertTrue(any('action=skip pending' in line for line in lines), lines)
                self.assertEqual(log.count('review_gate_runner_error_%s' % REPO), 1, log)
                self.assertNotIn('review_gate_no_runner', str(log))

    def test_reverify_after_fix_briefs_only_prior_fail_items_and_diff_since_last_verified_head(self):
        now = 1_700_000_000
        pr = self.pr(head=NEW, review='PASS')
        pr['comments'].insert(0, {
            'body': 'Verdict: FAIL head=%s verifier=ctx_v author=ctx_a\n- button click fails\n- missing aria label' % HEAD,
            'createdAt': '2026-11-14T10:00:00Z',
        })
        with tempfile.TemporaryDirectory() as root:
            spec_path = fw.build_babysit_spec(REPO, pr, 'verifier', ('claude', 'opus'), root)
            spec_text = Path(spec_path).read_text(encoding='utf-8')
            self.assertIn('%s..%s' % (HEAD, NEW), spec_text)
            self.assertIn('button click fails', spec_text)
            self.assertIn('missing aria label', spec_text)
            self.assertIn('prior FAIL items', spec_text)
            state = {'verifier_head': {REPO: {'7': HEAD}}}
            notes, released, starts = self.run_pass(pr, state, now, now - 10)
            self.assertEqual(starts, [])
            self.assertEqual(released, [])
            self.assertIn('%s..%s' % (HEAD, NEW), notes[0][1])
            self.assertIn('prior FAIL items', notes[0][1])


class GrokFallback(unittest.TestCase):
    """ADR 0003: a Grok verifier that fails or stalls gives that PR the next family. Fake starts, no waiting."""

    GROK = {'selected': {'provider': 'grok', 'model': 'grok-4.7', 'eligible': True}}
    AGY = {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}}

    def run_pass(self, state, code=0, workers=(), numbers=(7,), reason='folder trust prompt'):
        starts, issues, released = [], [], []
        with tempfile.TemporaryDirectory() as root:
            config = {
                'issue_scan': {'run': 'run_live', 'from_terminal': 'term_live', 'repo_roots': {REPO: root}},
                'babysit': {'repos': [REPO], 'startup': '/bin/true'},
            }
            prs = [dict(Sticky().pr(), number=number, headRefName='b%d' % number) for number in numbers]
            fw.babysit_pass(
                config, state, list(workers), pr_fetch=lambda _repo: prs,
                start_worker=lambda command: starts.append(command[command.index('--agent') + 1])
                or fw.BabysitStartResult(code, reason if code else '', 'ctx_new'),
                pick=lambda role, avoid_family=None, avoid_provider=None: self.AGY if avoid_provider == 'grok'
                else self.GROK,
                owner_check=lambda _pr: None, now=1_700_000_000, file_issue=issues.append,
                release_worker=lambda row: released.append(row['dispatchId']) or 'closed',
                pr_state_fetch=lambda _repo: prs,
            )
        return starts, issues

    def test_a_failed_start_falls_back_without_parking_and_files_one_issue(self):
        state = {}
        self.assertEqual(self.run_pass(state, code=1), (['grok'], ['o/r#7: folder trust prompt']))
        self.assertFalse(state.get('parked'))
        self.assertEqual(self.run_pass(state), (['antigravity'], []))

    def test_the_second_pr_in_one_pass_does_not_reuse_the_grok_slot(self):
        state = {}
        self.assertEqual(self.run_pass(state, numbers=(7, 8))[0], ['grok', 'antigravity'])
        self.assertNotIn('grok_fallback', state)

    def test_an_orca_fence_is_not_a_grok_fault(self):
        state = {}
        self.assertEqual(self.run_pass(state, code=1, reason='consumer_fenced'), (['grok'], []))
        self.assertNotIn('grok_fallback', state)

    def test_a_deferred_start_falls_back_with_no_issue(self):
        state = {}
        self.assertEqual(self.run_pass(state, code=4), (['grok'], []))
        self.assertEqual(self.run_pass(state), (['antigravity'], []))

    def test_a_dead_grok_verifier_is_replaced_by_the_next_family_in_the_same_pass(self):
        state = {}
        self.assertEqual(self.run_pass(state)[0], ['grok'])
        self.assertEqual(state['own_dispatches']['ctx_new']['agent'], 'grok')
        dead = {'dispatchId': 'ctx_new', 'workerState': 'failed', 'dispatchStatus': 'failed'}
        self.assertEqual(self.run_pass(state, workers=[dead]),
                         (['antigravity'], ['o/r#7: verifier ended with no Verdict']))
        self.assertEqual(state.get('startup_retried', {}), {})

    def test_the_issue_is_filed_once(self):
        created = []
        create = lambda *a, **k: created.append((a[0], a[1], k['labels']))
        fw.grok_fallback_issue('o/r#7: x', find=lambda *_: None, create=create)
        fw.grok_fallback_issue('o/r#8: y', find=lambda *_: 12, create=create)
        self.assertEqual(created, [(fw.FAULT_REPO, fw.GROK_FALLBACK_TITLE, ())])

    def test_pick_role_passes_avoid_provider(self):
        seen = []
        fw.pick_role('qa-sdet', run=lambda command, **_k: seen.append(command)
                     or subprocess.CompletedProcess(command, 0, '{}', ''), avoid_provider='grok')
        self.assertEqual(seen[0][-2:], ['--avoid-provider', 'grok'])


class Bounce(unittest.TestCase):
    def worker(self, title='fullstack-dev - build the thing', number=8):
        return {
            'dispatchId': 'ctx_b', 'terminal': 'term_b',
            'githubPullRequestNumber': number,
            '_task_title': title,
            'projection': {'role': 'worker', 'workspace': {'id': 'wt::/tmp/not-a-checkout'}},
        }

    def bounce(self, body, message=None, worker=None):
        sent = []
        state = {}
        config = {'issue_scan': {'repo_roots': {REPO: '/tmp/not-a-checkout'}}}
        message = message or {
            'id': 'm1', 'type': 'worker_done',
            'payload': json.dumps({'dispatchId': 'ctx_b', 'outcome': 'succeeded'}),
        }
        lines = fw.bounce_builder_dones(
            [message], [worker or self.worker()],
            lambda repo, number: body,
            lambda terminal, text: sent.append((terminal, text)),
            state, config,
        )
        return lines, sent, state

    def test_unchecked_acceptance_bounces_once(self):
        lines, sent, state = self.bounce('## Acceptance\n- [ ] open\n')
        self.assertIn('unchecked Acceptance items', lines[0])
        self.assertEqual(sent[0][0], 'term_b')
        self.assertIn('worker_done bounced:', sent[0][1])
        sent2 = []
        lines2 = fw.bounce_builder_dones(
            [{'id': 'm1', 'type': 'worker_done', 'payload': {'dispatchId': 'ctx_b'}}],
            [self.worker()], lambda _r, _n: '## Acceptance\n- [ ] open\n',
            lambda terminal, text: sent2.append((terminal, text)),
            state, {'issue_scan': {'repo_roots': {REPO: '/tmp/not-a-checkout'}}},
        )
        self.assertEqual(lines2, [])
        self.assertEqual(sent2, [])

    def test_missing_self_check_bounces_and_a_verifier_does_not(self):
        lines, sent, _state = self.bounce('## Acceptance\n- [x] done\n')
        self.assertIn('Self-check', lines[0])
        self.assertTrue(sent)
        lines, sent, _state = self.bounce(
            '## Acceptance\n- [ ] open\n',
            worker=self.worker('qa-sdet - verify PR #8'),
        )
        self.assertEqual(lines, [])
        self.assertEqual(sent, [])

    def test_a_failed_done_is_left_alone(self):
        lines, sent, _state = self.bounce(
            '## Acceptance\n- [ ] open\n',
            {'id': 'm9', 'type': 'worker_done', 'outcome': 'failed', 'payload': {'dispatchId': 'ctx_b'}},
        )
        self.assertEqual(lines, [])
        self.assertEqual(sent, [])

    def test_issue_builder_without_closes_or_refs_bounces(self):
        body = '## Acceptance\n- [x] done\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=sonnet\nDecisions: none\n'
        lines, sent, _state = self.bounce(body, worker=self.worker('fullstack-dev - #42'))
        self.assertIn('PR body needs Closes #42 or Refs #42', lines[0])
        self.assertTrue(sent)
        lines2, sent2, _state2 = self.bounce(
            'Closes #42\n\n' + body, worker=self.worker('fullstack-dev - #42'),
        )
        self.assertEqual(lines2, [])
        self.assertEqual(sent2, [])


class BounceReadersDecisions(unittest.TestCase):
    """#1882: worker_done passes the PR diff and the dispatch's ask record to pr-body-gate."""
    GOOD = ('Closes #42\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0\n'
            'Builder: agent=claude model=claude-opus-5-5\n')
    SHARED = ('diff --git a/lib/shared.py b/lib/shared.py\n--- a/lib/shared.py\n+++ b/lib/shared.py\n'
              '@@ -1,2 +1,2 @@ def shared(x):\n-    return x\n+    return x + 1\n')
    DONE = {'id': 'm1', 'type': 'worker_done', 'payload': {'dispatchId': 'ctx_b', 'outcome': 'succeeded'}}
    ASK = {'id': 'q1', 'type': 'question', 'from': 'term_b', 'payload': {'dispatchId': 'ctx_b'}}

    def bounce(self, body, diff=None, extra=(), messages=None):
        sent = []
        worker = {'dispatchId': 'ctx_b', 'terminal': 'term_b', 'githubPullRequestNumber': 8,
                  '_task_title': 'fullstack-dev - #42',
                  'projection': {'role': 'worker', 'workspace': {'id': 'wt::/tmp/not-a-checkout'}}}
        lines = fw.bounce_builder_dones(
            messages if messages is not None else [self.DONE, *extra], [worker], lambda _r, _n: body,
            lambda terminal, text: sent.append((terminal, text)), {},
            {'issue_scan': {'repo_roots': {REPO: '/tmp/not-a-checkout'}}},
            diff_of=lambda _r, _n: diff,
        )
        return lines, sent

    def test_shared_function_change_without_readers_bounces(self):
        lines, sent = self.bounce(self.GOOD + 'Decisions: none\n', diff=self.SHARED)
        self.assertEqual(len(lines), 1)
        self.assertIn('Readers:', lines[0])
        self.assertIn('Readers:', sent[0][1])

    def test_readers_section_passes(self):
        body = self.GOOD + 'Decisions: none\n\nReaders:\n- shared: lib/test_shared.py covers its caller\n'
        self.assertEqual(self.bounce(body, diff=self.SHARED), ([], []))

    def test_unreadable_diff_leaves_the_readers_rule_off(self):
        self.assertEqual(self.bounce(self.GOOD + 'Decisions: none\n', diff=None), ([], []))

    def test_no_ask_needs_decisions_and_an_ask_does_not(self):
        lines, _sent = self.bounce(self.GOOD)
        self.assertIn('Decisions:', lines[0])
        self.assertEqual(self.bounce(self.GOOD, extra=[self.ASK]), ([], []))
        self.assertEqual(self.bounce(self.GOOD + 'Decisions: none\n'), ([], []))

    def test_an_inbox_cut_at_its_limit_leaves_the_decisions_rule_off(self):
        filler = [{'id': 'f%d' % i, 'type': 'status', 'payload': {}} for i in range(fw.INBOX_LIMIT - 1)]
        self.assertEqual(self.bounce(self.GOOD, messages=[self.DONE] + filler), ([], []))


class OwnerReceiptGate(unittest.TestCase):
    def test_pr_owner_only_reason_checks_owner_receipt_in_repo_root(self):
        intent = 'docs/intent/a/intent.md'
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(['git', 'init', '-q', '-b', 'main', tmp], check=True)
            subprocess.run(['git', '-C', tmp, 'config', 'user.email', 't@example.invalid'], check=True)
            subprocess.run(['git', '-C', tmp, 'config', 'user.name', 'Test'], check=True)
            (Path(tmp) / 'docs/intent/a').mkdir(parents=True)
            (Path(tmp) / intent).write_text('Status: Proposed\n', encoding='utf-8')
            (Path(tmp) / 'AGENTS.md').write_text('base\n', encoding='utf-8')
            subprocess.run(['git', '-C', tmp, 'add', '-A'], check=True)
            subprocess.run(['git', '-C', tmp, 'commit', '-q', '-m', 'init'], check=True)
            base = subprocess.check_output(['git', '-C', tmp, 'rev-parse', 'HEAD'], text=True).strip()
            subprocess.run(['git', '-C', tmp, 'checkout', '-q', '-b', 'feat'], check=True)
            (Path(tmp) / intent).write_text('Status: Accepted 2026-11-28\n', encoding='utf-8')
            subprocess.run(['git', '-C', tmp, 'commit', '-qam', 'accept intent'], check=True)
            head_unapproved = subprocess.check_output(['git', '-C', tmp, 'rev-parse', 'HEAD'], text=True).strip()
            pr = {
                'number': 12,
                'baseRefOid': base,
                'headRefOid': head_unapproved,
                'files': [{'path': intent}],
            }
            reason = fw.pr_owner_only_reason(pr, repo_root=tmp)
            self.assertIsNotNone(reason)
            self.assertIn('without an Owner-approved: trailer', reason)
            subprocess.run(
                ['git', '-C', tmp, 'commit', '--amend', '-q', '-m', 'accept intent\n\nOwner-approved: owner 2026-11-15 (chat)'],
                check=True,
            )
            pr['headRefOid'] = subprocess.check_output(['git', '-C', tmp, 'rev-parse', 'HEAD'], text=True).strip()
            self.assertIsNone(fw.pr_owner_only_reason(pr, repo_root=tmp))

    def test_pr_owner_only_reason_lets_a_role_file_through_without_a_trailer(self):
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(['git', 'init', '-q', '-b', 'main', tmp], check=True)
            subprocess.run(['git', '-C', tmp, 'config', 'user.email', 't@example.invalid'], check=True)
            subprocess.run(['git', '-C', tmp, 'config', 'user.name', 'Test'], check=True)
            (Path(tmp) / 'AGENTS.md').write_text('base\n', encoding='utf-8')
            subprocess.run(['git', '-C', tmp, 'add', 'AGENTS.md'], check=True)
            subprocess.run(['git', '-C', tmp, 'commit', '-q', '-m', 'init'], check=True)
            base = subprocess.check_output(['git', '-C', tmp, 'rev-parse', 'HEAD'], text=True).strip()
            subprocess.run(['git', '-C', tmp, 'checkout', '-q', '-b', 'feat'], check=True)
            (Path(tmp) / 'AGENTS.md').write_text('changed\n', encoding='utf-8')
            subprocess.run(['git', '-C', tmp, 'commit', '-qam', 'edit agents'], check=True)
            head = subprocess.check_output(['git', '-C', tmp, 'rev-parse', 'HEAD'], text=True).strip()
            pr = {'number': 12, 'baseRefOid': base, 'headRefOid': head, 'files': [{'path': 'AGENTS.md'}]}
            self.assertIsNone(fw.pr_owner_only_reason(pr, repo_root=tmp))


class ClaudeModelLimitFailover(unittest.TestCase):
    """#3219: detect Claude per-model quota limits on failed/stopped workers, write fleet runtime pauses, and fail over once."""

    NOW = 1_798_527_600.0  # 2026-12-29T07:00:00Z (15:00+08:00)

    def _worker(
        self, did='ctx_fable', task_id='task_1', status='failed', worker_state='failed',
        agent='claude', model='claude-fable-5-2-high', title='#7|secops-finops', terminal='term_f1',
    ):
        return {
            'dispatchId': did,
            'taskId': task_id,
            'runId': 'run_1',
            'dispatchStatus': status,
            'workerState': worker_state,
            'terminal': terminal,
            'terminalState': 'active',
            '_task_title': title,
            'resource': {'worktreeId': 'path:/tmp/wt-fable'},
            'projection': {
                'provider': {'id': agent, 'model': model},
                'workspace': {'id': 'path:/tmp/wt-fable'},
            },
        }

    def _config(self):
        return {
            'runs': [{'id': 'run_1', 'terminal': 'term_coord'}],
            'issue_scan': {'startup': '/bin/true', 'from_terminal': 'term_coord'},
        }

    def _orca_screen(self, *lines):
        return json.dumps({'ok': True, 'result': {'terminal': {'tail': list(lines)}}})

    def _seed_usage_gate_env(self, tmp, pauses_path, claude_pct=62.0, pause_antigravity=False):
        """Seed isolated usage-gate state with Claude headroom (e.g. 62% used) so real usage-gate.py pick runs cleanly."""
        state_dir = Path(tmp) / 'ug-state'
        state_dir.mkdir(parents=True, exist_ok=True)
        now = fw.time.time()
        reset_ts = now + 5 * 86400
        (state_dir / 'claude-rate-limits.json').write_text(json.dumps({
            'seven_day': {'used_percentage': claude_pct, 'resets_at': reset_ts},
            '_written_at': now,
        }), encoding='utf-8')
        orca = Path(tmp) / 'orca'
        orca.write_text(
            '#!/bin/sh\n'
            'if [ "$2" = run-list ]; then echo \'{"ok":true,"result":{"runs":[{"id":"r1"}]}}\'; '
            'else echo \'{"ok":true,"result":{"workers":[]}}\'; fi\n',
            encoding='utf-8',
        )
        orca.chmod(0o755)
        cfg = json.loads((ROOT / 'usage-gate.config.json').read_text(encoding='utf-8'))
        cfg.pop('pauses', None)
        if pause_antigravity:
            future_iso = fw.datetime.datetime.fromtimestamp(
                int(now + 4 * 86400), tz=fw.datetime.timezone.utc
            ).strftime('%Y-%m-%dT%H:%M:%SZ')
            cfg['pauses'] = [{'provider': 'antigravity', 'until': future_iso, 'reason': 'test agy blocked'}]
        cfg_path = Path(tmp) / 'usage-gate.config.json'
        cfg_path.write_text(json.dumps(cfg), encoding='utf-8')
        return {
            'HOME': tmp,
            'USAGE_GATE_PRESETS': str(ROOT.parent / '.orca' / 'presets.json'),
            'USAGE_GATE_PROJECT_PRESETS': '',
            'USAGE_GATE_STATE': str(state_dir),
            'USAGE_GATE_ORCA': str(orca),
            'USAGE_GATE_CONFIG': str(cfg_path),
            'USAGE_GATE_RUNTIME_PAUSES': str(pauses_path),
            'USAGE_GATE_FLEET_PAUSES': str(Path(tmp) / 'no-fleet-pauses.json'),
            'USAGE_GATE_CLAUDE_POOLS': str(Path(tmp) / 'no-pools.json'),
            'USAGE_GATE_SSH': '',
            'HOST_TELEMETRY_FILE': str(Path(tmp) / 'no-host-telemetry.json'),
            'FLEET_PULL_CONFIG': str(Path(tmp) / 'no-pull.json'),
        }

    def test_detect_claude_model_quota_limit_parses_markers_and_reset_formats(self):
        hit = fw.detect_claude_model_quota_limit(
            "\x1b[31mYou've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)\x1b[0m",
            worker_model=None, now=self.NOW,
        )
        self.assertIsNotNone(hit)
        self.assertEqual(hit['provider'], 'claude/fable')
        self.assertEqual(hit['model'], 'fable')
        self.assertEqual(hit['until'], '2027-01-04T03:00:00+08:00')
        self.assertTrue(hit['reset_parsed'])

        hit_iso = fw.detect_claude_model_quota_limit(
            '{"error":{"code":"usageLimitReached","resetsAt":"2027-01-04T03:00:00Z"}}',
            worker_model='claude-fable-5-2-high', now=self.NOW,
        )
        self.assertIsNotNone(hit_iso)
        self.assertEqual(hit_iso['provider'], 'claude/fable')
        self.assertEqual(hit_iso['until'], '2027-01-04T03:00:00Z')
        self.assertEqual(hit_iso['marker'], 'usageLimitReached')
        self.assertTrue(hit_iso['reset_parsed'])

        hit_api_json = fw.detect_claude_model_quota_limit(
            'API Error: 429 {"type":"error","error":{"type":"usage_limit_reached","resets_at":"2027-01-04T03:00:00Z"}}',
            worker_model='fable', now=self.NOW,
        )
        self.assertIsNotNone(hit_api_json)
        self.assertEqual(hit_api_json['provider'], 'claude/fable')
        self.assertEqual(hit_api_json['until'], '2027-01-04T03:00:00Z')

        hit_unquoted = fw.detect_claude_model_quota_limit(
            'Error: usageLimitReached resetsAt=2027-01-04T03:00:00+08:00',
            worker_model='opus', now=self.NOW,
        )
        self.assertEqual(hit_unquoted['provider'], 'claude/opus')
        self.assertEqual(hit_unquoted['until'], '2027-01-04T03:00:00+08:00')

        hit_weekly = fw.detect_claude_model_quota_limit(
            'Weekly limit reached\nResets in 4h 30m',
            worker_model='sonnet', now=self.NOW,
        )
        self.assertEqual(hit_weekly['provider'], 'claude/sonnet')
        self.assertEqual(hit_weekly['until'], '2026-12-29T11:30:00Z')
        self.assertEqual(hit_weekly['marker'], 'Weekly limit')
        self.assertTrue(hit_weekly['reset_parsed'])

        hit_bullet = fw.detect_claude_model_quota_limit(
            'Weekly limit \u2219 resets 5pm (Asia/Taipei)',
            worker_model='fable', now=self.NOW,
        )
        self.assertIsNotNone(hit_bullet)
        self.assertEqual(hit_bullet['provider'], 'claude/fable')
        self.assertEqual(hit_bullet['until'], '2026-12-29T17:00:00+08:00')

        hit_fallback = fw.detect_claude_model_quota_limit(
            "You've hit your limit", worker_model='fable', now=self.NOW,
        )
        self.assertEqual(hit_fallback['provider'], 'claude/fable')
        self.assertEqual(hit_fallback['until'], '2026-12-29T09:00:00Z')
        self.assertFalse(hit_fallback['reset_parsed'])

        hit_past = fw.detect_claude_model_quota_limit(
            "You've hit your limit · resets Jan 1, 2020 at 3am (UTC)",
            worker_model='fable', now=self.NOW,
        )
        self.assertEqual(hit_past['until'], '2026-12-29T09:00:00Z')
        self.assertFalse(hit_past['reset_parsed'])

        hit_later = fw.detect_claude_model_quota_limit(
            "You've hit your limit · resets 5pm (Asia/Taipei)",
            worker_model='fable', now=self.NOW,
        )
        self.assertEqual(hit_later['until'], '2026-12-29T17:00:00+08:00')
        hit_tomorrow = fw.detect_claude_model_quota_limit(
            "You've hit your limit · resets 1pm (Asia/Taipei)",
            worker_model='fable', now=self.NOW,
        )
        self.assertEqual(hit_tomorrow['until'], '2026-12-30T13:00:00+08:00')

    def test_detect_matches_worker_watch_claude_stop_phrases_and_rejects_quoted_assertions(self):
        hit_weekly_phrase = fw.detect_claude_model_quota_limit(
            'You have hit your weekly limit (1% left)',
            worker_model='claude-fable-5-2-high', now=self.NOW,
        )
        self.assertIsNotNone(hit_weekly_phrase)
        self.assertEqual(hit_weekly_phrase['provider'], 'claude/fable')
        self.assertEqual(hit_weekly_phrase['marker'], 'Weekly limit')

        hit_weekly_contraction = fw.detect_claude_model_quota_limit(
            "You've hit your weekly limit · resets Jan 4, 2027 at 3am (Asia/Taipei)",
            worker_model='opus', now=self.NOW,
        )
        self.assertIsNotNone(hit_weekly_contraction)
        self.assertEqual(hit_weekly_contraction['provider'], 'claude/opus')
        self.assertEqual(hit_weekly_contraction['until'], '2027-01-04T03:00:00+08:00')

        hit_usage_no_colon = fw.detect_claude_model_quota_limit(
            'Claude usage limit reached. Your limit will reset at 5pm (Asia/Taipei)',
            worker_model='claude-opus-5-6', now=self.NOW,
        )
        self.assertIsNotNone(hit_usage_no_colon)
        self.assertEqual(hit_usage_no_colon['provider'], 'claude/opus')
        self.assertEqual(hit_usage_no_colon['marker'], 'usageLimitReached')
        self.assertEqual(hit_usage_no_colon['until'], '2026-12-29T17:00:00+08:00')
        self.assertTrue(hit_usage_no_colon['reset_parsed'])

        hit_usage_colon = fw.detect_claude_model_quota_limit(
            'Claude: usage limit reached. Resets in 3h',
            worker_model='sonnet', now=self.NOW,
        )
        self.assertIsNotNone(hit_usage_colon)
        self.assertEqual(hit_usage_colon['provider'], 'claude/sonnet')
        self.assertEqual(hit_usage_colon['until'], '2026-12-29T10:00:00Z')

        hit_your_usage = fw.detect_claude_model_quota_limit(
            "You've hit your usage limit",
            worker_model='fable', now=self.NOW,
        )
        self.assertIsNotNone(hit_your_usage)
        self.assertEqual(hit_your_usage['provider'], 'claude/fable')

        # Non-stop status warning and quoted assertions must never match
        for rejected in (
            'FAIL: banner should read "Weekly limit"',
            'AssertionError: "Claude usage limit reached" not in out',
            'expect(msg).toContain("You have hit your weekly limit")',
            'expected = \'{"error":{"code":"usageLimitReached"}}\'',
            '   ⚠ weekly limit: 25% left · resets at 1:03 PM on 20 Oct · /status',
            '  12 | Claude usage limit reached',
            '+ You have hit your weekly limit',
        ):
            with self.subTest(line=rejected):
                self.assertIsNone(fw.detect_claude_model_quota_limit(rejected, worker_model='fable', now=self.NOW))

    def test_runtime_pause_write_is_atomic_idempotent_locked_and_preserves_corrupt_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            pauses.write_text(json.dumps({
                'schema': 1,
                'pauses': [{'provider': 'grok', 'until': '2027-02-01T00:00:00Z', 'reason': 'existing'}],
            }), encoding='utf-8')
            res = fw.write_claude_model_runtime_pause(
                'claude-fable-5-2-high', '2027-01-04T03:00:00+08:00', 'runtime test',
                now=self.NOW, path=pauses,
            )
            self.assertTrue(res['ok'])
            self.assertTrue(res['written'])
            self.assertTrue(Path(str(pauses) + '.lock').exists())
            doc = json.loads(pauses.read_text(encoding='utf-8'))
            self.assertEqual(doc['schema'], 1)
            by_prov = {p['provider']: p for p in doc['pauses']}
            self.assertIn('grok', by_prov)
            self.assertEqual(by_prov['claude/fable']['scope'], 'fleet')
            self.assertEqual(by_prov['claude/fable']['until'], '2027-01-04T03:00:00+08:00')

            res2 = fw.write_claude_model_runtime_pause(
                'fable', '2027-01-02T00:00:00+08:00', 'shorter',
                now=self.NOW, path=pauses,
            )
            self.assertTrue(res2['ok'])
            self.assertFalse(res2['written'])
            self.assertEqual(
                {p['provider']: p for p in json.loads(pauses.read_text(encoding='utf-8'))['pauses']}['claude/fable']['until'],
                '2027-01-04T03:00:00+08:00',
            )

            longer_iso = '2027-01-10T00:00:00Z'
            local_longer = Path(tmp) / 'local-longer-pauses.json'
            local_longer.write_text(json.dumps({
                'schema': 1,
                'pauses': [{'provider': 'claude/fable', 'until': longer_iso, 'reason': 'manual longer pause'}],
            }), encoding='utf-8')
            res_long = fw.write_claude_model_runtime_pause(
                'fable', '2027-01-04T03:00:00+08:00', 'shorter runtime',
                now=self.NOW, path=local_longer,
            )
            self.assertTrue(res_long['ok'])
            self.assertTrue(res_long['written'])
            upgraded = json.loads(local_longer.read_text(encoding='utf-8'))['pauses'][0]
            self.assertEqual(upgraded['scope'], 'fleet')
            self.assertEqual(upgraded['until'], longer_iso)

            corrupt = Path(tmp) / 'corrupt-pauses.json'
            corrupt.write_text('{corrupt', encoding='utf-8')
            bad = fw.write_claude_model_runtime_pause(
                'fable', '2027-01-04T03:00:00+08:00', 'runtime test',
                now=self.NOW, path=corrupt,
            )
            self.assertFalse(bad['ok'])
            self.assertEqual(corrupt.read_text(encoding='utf-8'), '{corrupt')

    def test_runtime_pause_lock_oserror_fails_closed_and_emits_urgent_notice(self):
        with tempfile.TemporaryDirectory() as tmp:
            # Make parent path a regular file so entering _runtime_pauses_lock raises OSError (FileExistsError/NotADirectoryError)
            blocker_file = Path(tmp) / 'not-a-dir'
            blocker_file.write_text('x', encoding='utf-8')
            pauses = blocker_file / 'usage-gate-runtime-pauses.json'

            res = fw.write_claude_model_runtime_pause(
                'fable', '2027-01-04T03:00:00+08:00', 'runtime test',
                now=self.NOW, path=pauses,
            )
            self.assertFalse(res['ok'])
            self.assertFalse(res['written'])
            self.assertTrue(res['error'])

            # Also test lock file open OSError (lock path is an existing directory)
            pauses2 = Path(tmp) / 'pauses2.json'
            (Path(tmp) / 'pauses2.json.lock').mkdir()
            starts = []
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            state = {'own_dispatches': {'ctx_lock_err': {'kind': 'secops'}}}
            summary = fw.claude_model_limit_watch(
                self._config(), [self._worker(did='ctx_lock_err')], state=state, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                pauses_path=pauses2,
            )
            self.assertEqual(starts, [])
            self.assertEqual(summary['paused'], [])
            self.assertEqual(len(summary['blocked']), 1)
            self.assertEqual(len(summary['notices']), 1)
            self.assertIsInstance(summary['notices'][0], fw.Urgent)
            self.assertIn('could not write runtime pause', summary['notices'][0])
            self.assertTrue(state['own_dispatches']['ctx_lock_err']['startup_handled'])

    def test_failed_fable_worker_writes_fleet_pause_and_restarts_once_on_real_usage_gate_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            env = self._seed_usage_gate_env(tmp, pauses, claude_pct=62.0)
            env.pop('USAGE_GATE_CLI', None)
            now = fw.time.time()
            future_iso = fw.datetime.datetime.fromtimestamp(
                int(now + 4 * 86400), tz=fw.datetime.timezone.utc
            ).strftime('%Y-%m-%dT%H:%M:%SZ')
            screen = self._orca_screen(
                'Claude Code session ended',
                "You've hit your Fable limit · resets %s" % future_iso,
            )
            worker = self._worker(
                did='ctx_fable_1', task_id='task_sec_7', status='failed', worker_state='stopped',
                agent='claude', model='claude-fable-5-2-high', title='#7|secops-finops',
            )
            state = {'own_dispatches': {'ctx_fable_1': {'kind': 'secops', 'repo': REPO, 'pr': 7, 'head': HEAD}}}
            rpc_calls = []
            starts = []

            def fake_rpc(*args):
                rpc_calls.append(args)
                return {'ok': True}

            def fake_start(cmd):
                starts.append(cmd)
                return {'dispatchId': 'ctx_opus_backup'}

            with unittest.mock.patch.dict(os.environ, env, clear=False):
                os.environ.pop('USAGE_GATE_CLI', None)
                summary = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=now,
                    read=lambda _t, _e: screen, rpc_call=fake_rpc, run_restart=fake_start,
                    pauses_path=pauses,
                )
                summary2 = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=now + 60,
                    read=lambda _t, _e: screen, rpc_call=fake_rpc, run_restart=fake_start,
                    pauses_path=pauses,
                )

            self.assertEqual(len(summary['paused']), 1)
            self.assertEqual(summary['paused'][0]['provider'], 'claude/fable')
            self.assertEqual(summary['paused'][0]['until'], future_iso)
            doc = json.loads(pauses.read_text(encoding='utf-8'))
            self.assertEqual(len(doc['pauses']), 1)
            self.assertEqual(doc['pauses'][0]['provider'], 'claude/fable')
            self.assertEqual(doc['pauses'][0]['scope'], 'fleet')
            self.assertEqual(doc['pauses'][0]['until'], future_iso)

            self.assertEqual(len(starts), 1)
            cmd = starts[0]
            self.assertEqual(cmd[cmd.index('--retry-of') + 1], 'ctx_fable_1')
            self.assertEqual(cmd[cmd.index('--agent') + 1], 'claude')
            self.assertEqual(cmd[cmd.index('--model') + 1], 'opus')
            self.assertNotEqual(cmd[cmd.index('--model') + 1], 'fable')
            self.assertEqual(summary['restarted'][0]['newDispatchId'], 'ctx_opus_backup')
            self.assertTrue(state['own_dispatches']['ctx_fable_1']['restarted'])
            self.assertEqual(state['own_dispatches']['ctx_opus_backup']['retry_of'], 'ctx_fable_1')
            self.assertEqual(state['own_dispatches']['ctx_opus_backup']['model'], 'opus')
            self.assertEqual(summary2['restarted'], [])
            self.assertTrue(any(c[:2] == ('orchestration', 'worker-release') for c in rpc_calls))

    def test_non_quota_failures_never_write_pause_or_restart(self):
        cases = (
            ('test-failure', 'FAIL: test_checkout\nAssertionError: expected 200 got 500\nFAILED (failures=1)'),
            ('quoted-weekly-limit', 'FAIL: banner should read "Weekly limit"\nFAILED (failures=1)'),
            ('quoted-hit-limit', 'AssertionError: "You\'ve hit your limit" not found in output'),
            ('quoted-usage-limit', 'E       assert "usageLimitReached" in response.text'),
            ('quoted-json-fixture', 'expected = \'{"error":{"code":"usageLimitReached"}}\''),
            ('diff-weekly-limit', '+    expected = "Weekly limit reached"'),
            ('syntax-error', '  File "app.py", line 14\nSyntaxError: invalid syntax'),
            ('auth-error', 'Error: 401 Unauthorized: authentication_error: invalid x-api-key'),
            ('empty-output', ''),
        )
        for name, output in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as tmp:
                pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
                starts = []
                picks = []
                state = {}
                summary = fw.claude_model_limit_watch(
                    self._config(), [self._worker()], state=state, now=self.NOW,
                    read=lambda _t, _e, text=output: self._orca_screen(*text.splitlines()),
                    rpc_call=lambda *_a: {'ok': True},
                    pick=lambda *a, **kw: picks.append((a, kw)) or None,
                    run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_bad'},
                    pauses_path=pauses,
                )
                self.assertFalse(pauses.exists(), name)
                self.assertEqual(starts, [], name)
                self.assertEqual(picks, [], name)
                self.assertEqual(
                    summary, {'paused': [], 'restarted': [], 'blocked': [], 'deferred': [], 'notices': []}, name,
                )

    def test_live_succeeded_and_non_claude_workers_are_ignored(self):
        screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
        ignored = (
            self._worker(did='ctx_live', status='running', worker_state='ready'),
            self._worker(did='ctx_ok', status='completed', worker_state='succeeded'),
            self._worker(did='ctx_agy', agent='antigravity', model='claude-opus-4-6-thinking'),
            self._worker(did='ctx_agy_slash', agent='antigravity/claude-opus-4-6-thinking', model=''),
            self._worker(did='ctx_grok', agent='grok', model='grok-4.7'),
        )
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            reads = []
            starts = []
            summary = fw.claude_model_limit_watch(
                self._config(), list(ignored), state={}, now=self.NOW,
                read=lambda t, _e: reads.append(t) or screen,
                rpc_call=lambda *_a: {'ok': True},
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_x'},
                pauses_path=pauses,
            )
            self.assertEqual(reads, [])
            self.assertEqual(starts, [])
            self.assertFalse(pauses.exists())
            self.assertEqual(summary, {'paused': [], 'restarted': [], 'blocked': [], 'deferred': [], 'notices': []})

    def test_claude_slash_model_agent_form_pauses_and_restarts_on_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            worker = {
                'dispatchId': 'ctx_slash',
                'taskId': 'task_slash',
                'runId': 'run_1',
                'dispatchStatus': 'failed',
                'workerState': 'failed',
                'agent': 'claude/claude-opus-5-6',
                'terminal': 'term_slash',
                'terminalState': 'active',
                '_task_title': '#9|qa-sdet',
                'resource': {'worktreeId': 'path:/tmp/wt-slash'},
            }
            self.assertEqual(fw._worker_claude_identity(worker), (True, 'claude-opus-5-6'))
            rpc_calls = []
            starts = []

            def fake_rpc(*args):
                rpc_calls.append(args)
                if args[:2] == ('terminal', 'read'):
                    return {'terminal': {'tail': ["You've hit your limit · resets Jan 4, 2027 at 3am (Asia/Taipei)"]}}
                return {'ok': True}

            summary = fw.claude_model_limit_watch(
                self._config(), [worker], state={}, now=self.NOW,
                rpc_call=fake_rpc,
                pick=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_slash_backup'},
                pauses_path=pauses,
            )
            self.assertIn(('terminal', 'read', '--terminal', 'term_slash', '--screen'), rpc_calls)
            doc = json.loads(pauses.read_text(encoding='utf-8'))
            self.assertEqual(doc['pauses'][0]['provider'], 'claude/opus')
            self.assertEqual(doc['pauses'][0]['scope'], 'fleet')
            self.assertEqual(len(starts), 1)
            self.assertEqual(starts[0][starts[0].index('--agent') + 1], 'antigravity')
            self.assertEqual(starts[0][starts[0].index('--model') + 1], 'gemini-4-neon-high')
            self.assertEqual(summary['restarted'][0]['newDispatchId'], 'ctx_slash_backup')

    def test_transient_start_refusal_defers_without_releasing_and_retries_next_pass(self):
        for mode in ('return-code', 'raised-exception'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
                screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
                worker = self._worker(did='ctx_defer_' + mode, title='#7|secops-finops')
                state = {'own_dispatches': {worker['dispatchId']: {'kind': 'secops'}}}
                rpc_calls = []
                attempts = []

                def fake_restart(cmd, _mode=mode, _attempts=attempts):
                    _attempts.append(cmd)
                    if len(_attempts) == 1:
                        if _mode == 'return-code':
                            return 3
                        err = fw.OrcaReadError('orca CLI failed')
                        err.__cause__ = subprocess.CalledProcessError(4, cmd, '', 'host cap full')
                        raise err
                    return {'dispatchId': 'ctx_retry_ok'}

                summary1 = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=self.NOW,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *a: rpc_calls.append(a) or {'ok': True},
                    pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=fake_restart,
                    pauses_path=pauses,
                )
                self.assertEqual(len(summary1['deferred']), 1)
                self.assertEqual(summary1['restarted'], [])
                self.assertEqual(summary1['notices'], [])
                self.assertNotIn(worker['dispatchId'], state['claude_model_limit_handled'])
                self.assertTrue(state['own_dispatches'][worker['dispatchId']]['startup_handled'])
                self.assertFalse(any(c[:2] == ('orchestration', 'worker-release') for c in rpc_calls))

                summary2 = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=self.NOW + 60,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *a: rpc_calls.append(a) or {'ok': True},
                    pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=fake_restart,
                    pauses_path=pauses,
                )
                self.assertEqual(len(summary2['restarted']), 1)
                self.assertEqual(summary2['restarted'][0]['newDispatchId'], 'ctx_retry_ok')
                self.assertTrue(any(c[:2] == ('orchestration', 'worker-release') for c in rpc_calls))

    def test_missed_deadline_marks_startup_handled_and_defers_without_restarting(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            worker = self._worker(did='ctx_deadline', title='#7|secops-finops')
            state = {'own_dispatches': {'ctx_deadline': {'kind': 'secops'}}}
            starts = []
            with unittest.mock.patch.object(fw, 'start_fits_pass', return_value=False):
                summary = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=self.NOW,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *_a: {'ok': True},
                    pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                    pauses_path=pauses,
                )
            self.assertEqual(starts, [])
            self.assertEqual(len(summary['deferred']), 1)
            self.assertEqual(summary['deferred'][0]['reason'], 'deadline')
            self.assertTrue(state['own_dispatches']['ctx_deadline']['startup_handled'])
            self.assertNotIn('ctx_deadline', state['claude_model_limit_handled'])

    def test_all_backups_blocked_exit_3_fails_closed_without_restarting_or_crashing(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            env = self._seed_usage_gate_env(tmp, pauses, claude_pct=62.0, pause_antigravity=True)
            now = fw.time.time()
            future_iso = fw.datetime.datetime.fromtimestamp(
                int(now + 4 * 86400), tz=fw.datetime.timezone.utc
            ).strftime('%Y-%m-%dT%H:%M:%SZ')
            pauses.write_text(json.dumps({
                'schema': 1,
                'pauses': [{'provider': 'claude/opus', 'scope': 'fleet', 'until': future_iso, 'reason': 'opus out'}],
            }), encoding='utf-8')
            worker = self._worker(did='ctx_fable_blocked', title='#7|secops-finops')
            state = {'own_dispatches': {'ctx_fable_blocked': {'kind': 'secops'}}}
            starts = []
            screen = self._orca_screen("You've hit your Fable limit · resets %s" % future_iso)

            with unittest.mock.patch.dict(os.environ, env, clear=False):
                os.environ.pop('USAGE_GATE_CLI', None)
                summary = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=now,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *_a: {'ok': True},
                    run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                    pauses_path=pauses,
                )

            self.assertEqual(starts, [])
            self.assertEqual(len(summary['paused']), 1)
            self.assertEqual(len(summary['blocked']), 1)
            self.assertEqual(summary['blocked'][0]['reason'], 'no_backup')
            self.assertEqual(len(summary['notices']), 1)
            self.assertIsInstance(summary['notices'][0], fw.Urgent)
            self.assertIn('no backup model available', summary['notices'][0])
            self.assertTrue(state['own_dispatches']['ctx_fable_blocked']['startup_handled'])
            by_prov = {p['provider']: p for p in json.loads(pauses.read_text(encoding='utf-8'))['pauses']}
            self.assertIn('claude/fable', by_prov)
            self.assertIn('claude/opus', by_prov)

    def test_never_reuses_paused_model_even_if_pick_returns_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            starts = []
            screen = self._orca_screen("You've hit your limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            summary = fw.claude_model_limit_watch(
                self._config(), [self._worker(did='ctx_same', model='fable')], state={}, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'claude-fable-5-2-high', 'eligible': True}},
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(starts, [])
            self.assertEqual(summary['restarted'], [])
            self.assertEqual(summary['blocked'][0]['reason'], 'no_backup')

    def test_pick_role_exit_3_fails_closed_and_passes_skip_model(self):
        seen = []

        def fake_run(command, **_kw):
            seen.append(command)
            return subprocess.CompletedProcess(
                command, 3,
                stdout=json.dumps({'selected': {'provider': 'claude', 'model': 'opus'}, 'candidates': []}),
                stderr='queue',
            )

        data = fw.pick_role('secops-finops', run=fake_run, skip_model='fable')
        self.assertIn('--skip-model', seen[0])
        self.assertIn('fable', seen[0])
        self.assertIsNone(data['selected'])
        self.assertEqual(data['_returncode'], 3)

    def test_deferred_restart_never_extends_pause_or_rereads_screen(self):
        cases = (
            ('no-reset-fallback', "You've hit your Fable limit", self.NOW + 2 * 3600, self.NOW + 900),
            ('relative-reset', 'Weekly limit reached\nResets in 3h', self.NOW + 3 * 3600, self.NOW + 1800),
            ('clock-time-past-reset', "You've hit your Fable limit · resets 5pm (Asia/Taipei)",
             self.NOW + 2 * 3600, self.NOW + 3 * 3600),
        )
        for name, screen_text, expected_ts, later_now in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as tmp:
                pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
                worker = self._worker(did='ctx_def_' + name, title='#7|secops-finops')
                state = {'own_dispatches': {worker['dispatchId']: {'kind': 'secops'}}}
                reads = []
                attempts = []

                def fake_read(term, env, _text=screen_text, _reads=reads):
                    _reads.append((term, env))
                    return self._orca_screen(*_text.splitlines())

                def fake_restart(cmd, _attempts=attempts):
                    _attempts.append(cmd)
                    if len(_attempts) <= 2:
                        return 3
                    return {'dispatchId': 'ctx_ok_' + name}

                s1 = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=self.NOW,
                    read=fake_read, rpc_call=lambda *_a: {'ok': True},
                    pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=fake_restart, pauses_path=pauses,
                )
                self.assertEqual(len(s1['paused']), 1)
                self.assertEqual(len(s1['deferred']), 1)
                first_until = json.loads(pauses.read_text(encoding='utf-8'))['pauses'][0]['until']
                self.assertEqual(int(fw._sibling('usage_gate_family', 'usage-gate.py').epoch(first_until)), int(expected_ts))
                self.assertEqual(len(reads), 1)

                # Second deferred pass at later_now must NOT re-read screen or extend pause
                s2 = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=later_now,
                    read=fake_read, rpc_call=lambda *_a: {'ok': True},
                    pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=fake_restart, pauses_path=pauses,
                )
                self.assertEqual(s2['paused'], [])
                self.assertEqual(len(s2['deferred']), 1)
                self.assertEqual(len(reads), 1)
                self.assertEqual(
                    json.loads(pauses.read_text(encoding='utf-8'))['pauses'][0]['until'],
                    first_until,
                )

                # Third pass succeeds and clears deferred
                s3 = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=later_now + 60,
                    read=fake_read, rpc_call=lambda *_a: {'ok': True},
                    pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=fake_restart, pauses_path=pauses,
                )
                self.assertEqual(len(s3['restarted']), 1)
                self.assertEqual(len(reads), 1)
                self.assertNotIn(worker['dispatchId'], state['claude_model_limit_deferred'])
                self.assertEqual(
                    json.loads(pauses.read_text(encoding='utf-8'))['pauses'][0]['until'],
                    first_until,
                )

    def test_transient_pick_errors_defer_without_false_no_backup_notice_and_retry(self):
        cases = (
            ('pick-none-timeout', lambda _r, **_kw: None),
            ('pick-exit-4-unknown', lambda _r, **_kw: {'selected': None, '_returncode': 4}),
            ('pick-exception', lambda _r, **_kw: (_ for _ in ()).throw(RuntimeError('boom'))),
        )
        for name, bad_pick in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as tmp:
                pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
                screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
                worker = self._worker(did='ctx_pick_' + name, title='#7|qa-sdet')
                worker['_host'] = 'env_remote'
                worker['projection']['host'] = {'kind': 'remote', 'id': 'env_remote'}
                state = {'own_dispatches': {worker['dispatchId']: {'kind': 'verifier', 'avoid_family': 'gemini'}}}
                rpc_calls = []
                starts = []

                s1 = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=self.NOW,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *a: rpc_calls.append(a) or {'ok': True},
                    pick=bad_pick,
                    run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                    pauses_path=pauses,
                )
                self.assertEqual(starts, [])
                self.assertEqual(s1['blocked'], [])
                self.assertEqual(s1['notices'], [])
                self.assertEqual(len(s1['deferred']), 1)
                self.assertNotIn(worker['dispatchId'], state['claude_model_limit_handled'])
                self.assertIn(worker['dispatchId'], state['claude_model_limit_deferred'])
                self.assertFalse(any(c[:2] == ('orchestration', 'worker-release') for c in rpc_calls))

                # reconcile_remote_completions must NOT prematurely release a deferred remote worker
                rec_notices = fw.reconcile_remote_completions(self._config(), state, [worker], [], lambda *a: rpc_calls.append(a) or {'ok': True})
                self.assertEqual(rec_notices, [])
                self.assertFalse(any(c[:2] == ('orchestration', 'worker-release') for c in rpc_calls))

                # Next pass when pick recovers restarts on backup and clears deferred
                s2 = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=self.NOW + 60,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *a: rpc_calls.append(a) or {'ok': True},
                    pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_recovered'},
                    pauses_path=pauses,
                )
                self.assertEqual(len(s2['restarted']), 1)
                self.assertEqual(s2['restarted'][0]['newDispatchId'], 'ctx_recovered')
                self.assertNotIn(worker['dispatchId'], state['claude_model_limit_deferred'])
                self.assertIn(worker['dispatchId'], state['claude_model_limit_handled'])

    def test_older_claude_ai_limit_same_task_dedup_and_pass_count(self):
        hit = fw.detect_claude_model_quota_limit(
            'Claude AI usage limit reached|1799031600',
            worker_model='claude-fable-5-2-high', now=self.NOW,
        )
        self.assertIsNotNone(hit)
        self.assertEqual(hit['provider'], 'claude/fable')
        self.assertEqual(hit['marker'], 'usageLimitReached')
        self.assertEqual(hit['until'], '2027-01-04T03:00:00Z')
        self.assertTrue(hit['reset_parsed'])

        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            w1 = self._worker(did='ctx_dup_1', task_id='task_shared', title='#7|secops-finops')
            w2 = self._worker(did='ctx_dup_2', task_id='task_shared', title='#7|secops-finops')
            starts = []
            fw.begin_pass_counts()
            try:
                summary = fw.claude_model_limit_watch(
                    self._config(), [w1, w2], state={}, now=self.NOW,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *_a: {'ok': True},
                    pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_only_one'},
                    pauses_path=pauses,
                )
                self.assertEqual(len(starts), 1)
                self.assertEqual(len(summary['restarted']), 1)
                self.assertEqual(fw._PASS.worker_starts, 1)
            finally:
                fw._PASS = None

    def test_main_runs_claude_model_limit_watch_before_reconcile_remote_completions(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            cfg_path = Path(tmp) / 'config.json'
            state_path = Path(tmp) / 'state.json'
            cfg_data = {
                'runs': [{'id': 'run_1', 'terminal': 'term_coord'}],
                'issue_scan': {'startup': '/bin/true', 'from_terminal': 'term_coord'},
                'host_caps': {'local': 2, 'remote1': 2},
            }
            cfg_path.write_text(json.dumps(cfg_data), encoding='utf-8')
            remote_worker = {
                'dispatchId': 'ctx_remote_fable',
                'taskId': 'task_rem_1',
                'runId': 'run_1',
                'dispatchStatus': 'failed',
                'workerState': 'failed',
                'terminalState': 'active',
                '_host': 'env_remote1',
                '_host_terminal': 'term_rem_1',
                '_task_title': '#7|secops-finops',
                'resource': {'worktreeId': 'path:/tmp/wt-rem'},
                'projection': {
                    'provider': {'id': 'claude', 'model': 'claude-fable-5-2-high'},
                    'host': {'kind': 'remote', 'id': 'env_remote1'},
                    'workspace': {'id': 'path:/tmp/wt-rem'},
                },
            }
            events = []
            released = set()

            def fake_rpc(*args):
                events.append(args)
                if args[:2] == ('terminal', 'read'):
                    if 'ctx_remote_fable' in released:
                        raise fw.OrcaReadError('terminal_not_found')
                    return {'terminal': {'tail': ["You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)"]}}
                if args[:2] == ('orchestration', 'worker-release'):
                    released.add(args[args.index('--dispatch') + 1])
                    return {'ok': True}
                if args and args[0] == 'bash':
                    return {'dispatchId': 'ctx_remote_backup'}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {'ok': True}

            def fake_reconcile(config, state, workers, messages, rpc_call):
                events.append(('reconcile_remote_completions',))
                return real_reconcile(config, state, workers, messages, rpc_call)

            real_reconcile = fw.reconcile_remote_completions
            env = dict(os.environ, USAGE_GATE_RUNTIME_PAUSES=str(pauses))
            patches = [
                unittest.mock.patch.dict(os.environ, env, clear=False),
                unittest.mock.patch.object(sys, 'argv', ['fleet-watch.py', '--config', str(cfg_path), '--state', str(state_path)]),
                unittest.mock.patch.object(fw, 'resolve_pass_config', return_value=(cfg_data, None)),
                unittest.mock.patch.object(fw, 'coordinator_stage', return_value=([], False)),
                unittest.mock.patch.object(fw, 'read_orca_inventory', return_value={
                    'workers': [remote_worker], 'messages': [], 'alive': {'run_1': True}, 'leads': {},
                }),
                unittest.mock.patch.object(fw, 'fleet_rows', return_value=[remote_worker]),
                unittest.mock.patch.object(fw, 'rpc', side_effect=fake_rpc),
                unittest.mock.patch.object(fw, 'reconcile_remote_completions', side_effect=fake_reconcile),
                unittest.mock.patch.object(fw, 'pick_role', return_value={
                    'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True},
                }),
                unittest.mock.patch.object(fw, 'github_rate_limit_remaining', return_value=5000),
                unittest.mock.patch.object(fw, 'deliver_notices', return_value=None),
                unittest.mock.patch.object(fw, 'drain_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'usage_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'workflow_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'main_red_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'backup_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'heavy_gate_notices', return_value=([], [])),
                unittest.mock.patch.object(fw, 'wrap_up_notices', return_value=([], [])),
                unittest.mock.patch.object(fw, 'stale_board_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'fleet_pull_after_ship_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'template_pin_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'template_sync_reconcile', return_value=[]),
                unittest.mock.patch.object(fw, 'changelog_fragment_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'stale_worktree_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'orphan_reaper_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'mailbox_alert_pass', return_value=[]),
                unittest.mock.patch.object(fw, 'agy_probe_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'claude_health_probe_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'local_network_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'idle_seat_pass', return_value=([], [])),
                unittest.mock.patch.object(fw, 'babysit_pass', return_value=([], [], [])),
                unittest.mock.patch.object(fw, 'issue_scan_pass', return_value=([], [])),
                unittest.mock.patch.object(fw, 'worker_stall_pass', return_value=([], [])),
                unittest.mock.patch.object(fw, 'worker_budget_pass', return_value=([], [])),
                unittest.mock.patch.object(fw, 'hung_child_pass', return_value=([], None)),
                unittest.mock.patch.object(fw, 'worker_signal_pass', return_value=([], [])),
                unittest.mock.patch.object(fw, 'worker_duration_pass', return_value=([], [])),
                unittest.mock.patch.object(fw, 'ci_hang_pass', return_value=([], [])),
                unittest.mock.patch.object(fw, 'unread_nudge_pass', return_value=[]),
                unittest.mock.patch.object(fw, 'orphan_terminal_sweep', return_value=[]),
                unittest.mock.patch.object(fw, 'start_unknown_reaper', return_value=[]),
                unittest.mock.patch.object(fw, 'quiet_ready_reaper', return_value=[]),
                unittest.mock.patch.object(fw, 'parked_unread_pass', return_value=[]),
                unittest.mock.patch.object(fw, 'gone_remote_dispatch_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'unanswered_ask_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'write_open_work', return_value=None),
                unittest.mock.patch.object(fw, 'update_done_holds', return_value=None),
                unittest.mock.patch.object(fw, 'send_done_hold_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'enrich_failed_worker_show', return_value=None),
                unittest.mock.patch.object(fw, 'pr_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'tier0_audit_pass', return_value=([], [])),
                unittest.mock.patch.object(fw, 'tracking_epic_pass', return_value=[]),
                unittest.mock.patch.object(fw, 'open_handoff_pass', return_value=[]),
                unittest.mock.patch.object(fw, 'heavy_jobs_pass', return_value=None),
                unittest.mock.patch.object(fw, 'sim_stall_pass', return_value=[]),
                unittest.mock.patch.object(fw, 'agy_signin_notices', return_value=[]),
                unittest.mock.patch.object(fw, 'grok_weekly_limit_watch', return_value=None),
                unittest.mock.patch.object(fw, 'fleet_terminal_titles', return_value={}),
            ]
            with fw.contextlib.ExitStack() as stack:
                for p in patches:
                    stack.enter_context(p)
                rc = fw._main()

            self.assertEqual(rc, 0)
            read_idx = next(i for i, e in enumerate(events) if e[:2] == ('terminal', 'read'))
            reconcile_idx = next(i for i, e in enumerate(events) if e == ('reconcile_remote_completions',))
            self.assertLess(read_idx, reconcile_idx)
            self.assertIn(('terminal', 'read', '--terminal', 'term_rem_1', '--screen', '--environment', 'env_remote1'), events)
            doc = json.loads(pauses.read_text(encoding='utf-8'))
            self.assertEqual(doc['pauses'][0]['provider'], 'claude/fable')
            self.assertEqual(doc['pauses'][0]['scope'], 'fleet')
            self.assertEqual(sum(1 for e in events if e and e[0] == 'bash'), 1)
            self.assertEqual(sum(1 for e in events if e[:2] == ('orchestration', 'worker-release')), 1)


if __name__ == '__main__':
    unittest.main()
