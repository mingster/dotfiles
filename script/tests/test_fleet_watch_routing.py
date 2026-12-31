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


class FailPmTransientRetry(unittest.TestCase):
    """dotfiles #3229: transient start_fail_pm refusals retry and remote seats bypass local refusal."""

    PICK = {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high'}}

    def _config(self, enabled=True, host='local', local_host=None, host_caps=None, work_order=None):
        cfg = {
            'issue_scan': {
                'enabled': enabled,
                'repos': [REPO],
                'pr_repos': [REPO],
                'run': 'run_x',
                'from_terminal': 'term_coord',
                'host': host,
                'agent': 'cursor',
                'model': 'm1',
                'repo_roots': {REPO: '/work/app'},
            },
            'host_caps': dict(host_caps) if host_caps is not None else {host: 4},
            'config_mtime': 1,
            'work_order': work_order,
        }
        if local_host is not None:
            cfg['local_host'] = local_host
        return cfg

    def _pr(self, label='Verdict', body='Closes #5\nBuilder: agent=claude model=opus', comments=None):
        if comments is None:
            comments = [{'body': '%s: FAIL head=%s\nmissing coverage' % (label, HEAD),
                         'url': 'https://github.com/o/r/pull/9#issuecomment-1',
                         'createdAt': '2026-12-29T00:00:00Z'}]
        return {
            'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD,
            'headRefName': 'me/issue-5', 'body': body, 'comments': list(comments),
            'statusCheckRollup': [], 'labels': [],
        }

    def _fake_rpc(self, *args):
        if args[:2] == ('repo', 'list'):
            return {'repos': [{'id': 'repo_1', 'path': '/work/app'}]}
        raise fw.OrcaReadError('unexpected %s' % (args,))

    def _run(self, prs, state, config=None, workers=(), admit_fn=None, start=None, pick_fn=None, host_loads=None):
        starts = []
        cfg = config if config is not None else self._config()
        admit = admit_fn or (lambda *_a: {'admitted': True, 'occupied': 0})
        picker = pick_fn if pick_fn is not None else (lambda _role, **_kw: self.PICK)

        def start_worker(command):
            starts.append(command)
            return start(command) if start else fw.BabysitStartResult(0, '', 'ctx_pm1')

        with unittest.mock.patch.object(fw, 'rpc', side_effect=self._fake_rpc):
            notices, bits = fw.issue_scan_pass(
                cfg, state, 1, list(workers),
                pr_fetch=lambda _r: prs, list_issues=lambda _r: [],
                gate_check=lambda _c: True, admit_fn=admit,
                start_worker=start_worker, act=lambda _c: 0,
                pick_fn=picker, host_loads=host_loads,
            )
        return starts, [str(n) for n in notices], bits

    def _live_worker(self, title='#7|fullstack-dev', role='fullstack-dev', did='ctx_w1'):
        return {
            'terminal': 'term_%s' % did, 'dispatchId': did, 'role': role,
            'workerState': 'running', 'dispatchStatus': 'dispatched', 'terminalState': 'active',
            'projection': {'role': 'worker', 'liveness': {'verdict': 'live'}},
            '_repo': REPO, '_task_title': title,
        }

    def _released_builder(self):
        return {
            'terminal': 'term_b', 'dispatchId': 'ctx_b', 'prNumber': 9, 'role': 'fullstack-dev',
            'workerState': 'stopped', 'dispatchStatus': 'completed', 'terminalState': 'released',
            'released': True, '_repo': REPO, '_task_title': '#5|fullstack-dev',
        }

    def test_transient_refusals_leave_fail_noted_unset_and_retry_on_next_tick(self):
        cases = (
            ('host refused',
             lambda: (self._config(), [], lambda *_a: {'admitted': False, 'reason': 'load 1.25 >= 0.70'}, None, None)),
            ('host_cap',
             lambda: (self._config(), [], lambda *_a: {'admitted': True, 'occupied': 4}, None, None)),
            ('max_workers',
             lambda: (self._config(work_order={'min_active': 1, 'target_workers': 1, 'max_workers': 1}),
                      [self._live_worker()], lambda *_a: {'admitted': True, 'occupied': 0}, None, None)),
            ('issue scan drained',
             lambda: (self._config(enabled=False), [], lambda *_a: {'admitted': True, 'occupied': 0}, None, None)),
            ('no architect-pm model free',
             lambda: (self._config(), [], lambda *_a: {'admitted': True, 'occupied': 0}, None, lambda _r, **_kw: None)),
            ('usage_gate start exit',
             lambda: (self._config(), [], lambda *_a: {'admitted': True, 'occupied': 0},
                      lambda _c: fw.BabysitStartResult(2, 'usage_gate: provider depleted'), None)),
            ('timeout start exit',
             lambda: (self._config(), [], lambda *_a: {'admitted': True, 'occupied': 0},
                      lambda _c: fw.BabysitStartResult(1, 'timed out after 180s'), None)),
        )
        for label, build_tick1 in cases:
            with self.subTest(case=label):
                state = {'issue_scan_backlog_sweep_at': 1}
                cfg1, workers1, admit1, start1, pick1 = build_tick1()
                starts1, notices1, _bits1 = self._run(
                    [self._pr()], state, config=cfg1, workers=workers1,
                    admit_fn=admit1, start=start1, pick_fn=pick1,
                )
                self.assertFalse(state.get('issue_scan_fail_noted', {}).get(REPO, {}).get(HEAD), (label, notices1))
                if start1 is None:
                    self.assertEqual(starts1, [], label)
                self.assertTrue(any('not started:' in n for n in notices1), (label, notices1))

                starts2, notices2, bits2 = self._run([self._pr()], state)
                self.assertEqual(len(starts2), 1, (label, notices2))
                self.assertIn('fail_pm_start=9', bits2, label)
                self.assertTrue(state['issue_scan_fail_noted'][REPO][HEAD], label)

                starts3, notices3, _bits3 = self._run([self._pr()], state)
                self.assertEqual((starts3, notices3), ([], []), label)

    def test_released_builder_verdict_fail_retries_and_starts_pm_after_transient_refusal(self):
        state = {'issue_scan_backlog_sweep_at': 1}
        pr = self._pr(label='Verdict')
        released = [self._released_builder()]

        starts1, notices1, bits1 = self._run(
            [pr], state, workers=released,
            admit_fn=lambda *_a: {'admitted': False, 'reason': 'load 1.25 >= 0.70'},
        )
        self.assertEqual(starts1, [])
        self.assertIn('rework_fail_digest=9', bits1)
        self.assertNotIn('rework_fail_builder=9', bits1)
        self.assertFalse(state.get('issue_scan_fail_noted', {}).get(REPO, {}).get(HEAD), notices1)

        starts2, notices2, bits2 = self._run([pr], state, workers=released)
        self.assertEqual(len(starts2), 1, notices2)
        self.assertEqual(starts2[0][starts2[0].index('--title') + 1], '#5|architect-pm')
        self.assertIn('fail_pm_start=9', bits2)
        self.assertIn('FAIL: architect-pm started ctx_pm1 for #9', notices2)
        self.assertTrue(state['issue_scan_fail_noted'][REPO][HEAD])

    def test_terminal_refusals_still_mark_fail_noted_and_do_not_retry(self):
        old_a, old_b = '1' * 40, '2' * 40
        cases = (
            ('two-fail rule', self._pr(comments=[
                {'body': 'Review: FAIL head=%s\nfirst' % old_a},
                {'body': 'Review: FAIL head=%s\nsecond' % old_b},
                {'body': 'Review: FAIL head=%s\nthird' % HEAD},
            ]), []),
            ('mechanical', self._pr(comments=[
                {'body': 'Review: FAIL head=%s\nClass: mechanical agent=grok\n- [ ] fix typo' % HEAD},
            ]), []),
            ('paperwork', self._pr(comments=[
                {'body': 'Verdict: FAIL head=%s\n- [ ] add the Self-check output' % HEAD},
            ]), []),
            ('no closing issue', self._pr(body=''), []),
            ('live architect-pm', self._pr(), [self._live_worker(title='#5|architect-pm', role='architect-pm', did='ctx_pm0')]),
        )
        for label, pr, workers in cases:
            with self.subTest(case=label):
                state = {'issue_scan_backlog_sweep_at': 1}
                starts1, notices1, _bits1 = self._run([pr], state, workers=workers)
                self.assertEqual(starts1, [], (label, notices1))
                self.assertTrue(state.get('issue_scan_fail_noted', {}).get(REPO, {}).get(HEAD), (label, notices1))

                starts2, notices2, _bits2 = self._run([pr], state, workers=workers)
                self.assertEqual((starts2, notices2), ([], []), label)

    def test_local_refusal_and_local_cap_do_not_block_fail_pm_when_remote_host_has_seat(self):
        cfg = self._config(host='niteking', local_host='niteking', host_caps={'niteking': 4, 'mini5': 8})
        for label, local_receipt in (
            ('local load refused', {'admitted': False, 'reason': 'load 1.25 >= 0.70'}),
            ('local host cap', {'admitted': True, 'occupied': 4, 'cap': 4}),
        ):
            with self.subTest(case=label):
                state = {'issue_scan_backlog_sweep_at': 1}

                def admit(host, *_a, local=local_receipt):
                    if host == 'niteking':
                        return local
                    return {'admitted': True, 'occupied': 2, 'cap': 8}

                starts, notices, bits = self._run([self._pr()], state, config=cfg, admit_fn=admit)
                self.assertEqual(len(starts), 1, (label, notices))
                self.assertNotIn('--on', starts[0], label)
                self.assertIn('fail_pm_start=9', bits, label)
                self.assertTrue(state['issue_scan_fail_noted'][REPO][HEAD], label)

    def test_local_refusal_with_all_remote_hosts_full_defers_then_retries_when_remote_opens(self):
        cfg = self._config(host='niteking', local_host='niteking', host_caps={'niteking': 4, 'mini5': 8})
        state = {'issue_scan_backlog_sweep_at': 1}

        def admit_all_busy(host, *_a):
            if host == 'niteking':
                return {'admitted': False, 'reason': 'load 1.25 >= 0.70'}
            return {'admitted': True, 'occupied': 8, 'cap': 8}

        starts1, notices1, _bits1 = self._run([self._pr()], state, config=cfg, admit_fn=admit_all_busy)
        self.assertEqual(starts1, [], notices1)
        self.assertTrue(any('host refused' in n for n in notices1), notices1)
        self.assertFalse(state.get('issue_scan_fail_noted', {}).get(REPO, {}).get(HEAD))

        def admit_remote_free(host, *_a):
            if host == 'niteking':
                return {'admitted': False, 'reason': 'load 1.25 >= 0.70'}
            return {'admitted': True, 'occupied': 6, 'cap': 8}

        starts2, notices2, bits2 = self._run([self._pr()], state, config=cfg, admit_fn=admit_remote_free)
        self.assertEqual(len(starts2), 1, notices2)
        self.assertNotIn('--on', starts2[0])
        self.assertIn('fail_pm_start=9', bits2)
        self.assertTrue(state['issue_scan_fail_noted'][REPO][HEAD])

    def test_pass_budget_and_remote_max_workers_or_load_breach_defer_and_retry(self):
        state = {'issue_scan_backlog_sweep_at': 1}
        with unittest.mock.patch.object(fw, 'start_allowed', return_value=False):
            starts1, notices1, _bits1 = self._run([self._pr()], state)
        self.assertEqual(starts1, [], notices1)
        self.assertTrue(any('pass budget' in n for n in notices1), notices1)
        self.assertFalse(state.get('issue_scan_fail_noted', {}).get(REPO, {}).get(HEAD))
        starts2, notices2, bits2 = self._run([self._pr()], state)
        self.assertEqual(len(starts2), 1, notices2)
        self.assertIn('fail_pm_start=9', bits2)

        cfg = self._config(
            host='niteking', local_host='niteking', host_caps={'niteking': 4, 'mini5': 8},
            work_order={'min_active': 1, 'target_workers': 1, 'max_workers': 1},
        )
        state_mw = {'issue_scan_backlog_sweep_at': 1}

        def admit_remote(host, *_a):
            if host == 'niteking':
                return {'admitted': False, 'reason': 'load 1.25 >= 0.70'}
            return {'admitted': True, 'occupied': 1, 'cap': 8}

        starts_mw1, notices_mw1, _bits_mw1 = self._run(
            [self._pr()], state_mw, config=cfg, workers=[self._live_worker()], admit_fn=admit_remote,
        )
        self.assertEqual(starts_mw1, [], notices_mw1)
        self.assertTrue(any('max_workers' in n for n in notices_mw1), notices_mw1)
        self.assertFalse(state_mw.get('issue_scan_fail_noted', {}).get(REPO, {}).get(HEAD))

        starts_mw2, notices_mw2, bits_mw2 = self._run(
            [self._pr()], state_mw, config=cfg, workers=[], admit_fn=admit_remote,
        )
        self.assertEqual(len(starts_mw2), 1, notices_mw2)
        self.assertIn('fail_pm_start=9', bits_mw2)
        self.assertTrue(state_mw['issue_scan_fail_noted'][REPO][HEAD])

        cfg_hw = self._config(host='niteking', local_host='niteking', host_caps={'niteking': 4, 'mini5': 8})
        state_hw = {'issue_scan_backlog_sweep_at': 1}
        breached = {'mini5': {'load_1m': 20.0, 'cores': 8, 'free_gb': 16.0, 'mem_pressure': 'normal'}}
        healthy = {'mini5': {'load_1m': 1.0, 'cores': 8, 'free_gb': 16.0, 'mem_pressure': 'normal'}}
        starts_hw1, notices_hw1, _bits_hw1 = self._run(
            [self._pr()], state_hw, config=cfg_hw, admit_fn=admit_remote, host_loads=breached,
        )
        self.assertEqual(starts_hw1, [], notices_hw1)
        self.assertFalse(state_hw.get('issue_scan_fail_noted', {}).get(REPO, {}).get(HEAD))
        starts_hw2, notices_hw2, bits_hw2 = self._run(
            [self._pr()], state_hw, config=cfg_hw, admit_fn=admit_remote, host_loads=healthy,
        )
        self.assertEqual(len(starts_hw2), 1, notices_hw2)
        self.assertIn('fail_pm_start=9', bits_hw2)


class _SweepFakeOrca:
    """Fake Orca RPC for orphan terminal and finished worktree sweep tests (#3230)."""

    def __init__(self, terminals=None, worktrees=None, fail=None, truncated=None):
        self.terminals = {k: list(v) for k, v in (terminals or {}).items()}
        self.worktrees = {k: list(v) for k, v in (worktrees or {}).items()}
        self.fail = set(fail or ())
        self.truncated = set(truncated or ())
        self.calls = []

    def __call__(self, *args):
        self.calls.append(tuple(args))
        items = list(args)
        env = ''
        if '--environment' in items:
            idx = items.index('--environment')
            env = items[idx + 1]
            del items[idx:idx + 2]
        verb = tuple(items[:2])
        if verb in self.fail or (env, verb) in self.fail:
            raise fw.OrcaReadError('rpc failed for %s %s' % (env or 'local', verb))
        if verb == ('terminal', 'list'):
            return {'terminals': list(self.terminals.get(env, []))}
        if verb == ('terminal', 'close'):
            handle = items[items.index('--terminal') + 1]
            self.terminals[env] = [t for t in self.terminals.get(env, []) if t.get('handle') != handle]
            return {'ok': True}
        if verb == ('worktree', 'list'):
            out = {'worktrees': list(self.worktrees.get(env, []))}
            if env in self.truncated:
                out['truncated'] = True
            return out
        if verb == ('worktree', 'rm'):
            sel = items[items.index('--worktree') + 1]
            path = sel[len('path:'):] if sel.startswith('path:') else sel
            if (env, 'rm', path) in self.fail:
                raise fw.OrcaReadError('rm failed')
            self.worktrees[env] = [w for w in self.worktrees.get(env, []) if w.get('path') != path]
            return {'ok': True}
        return {}


class _SweepBase(unittest.TestCase):
    NOW = 2_000_000
    IDLE_TERM = (NOW - 20 * 60) * 1000
    FRESH_TERM = (NOW - 60) * 1000
    OLD_ACT = (NOW - 10 * 60) * 1000
    RECENT_ACT = (NOW - 120) * 1000
    COORD = 'term_coord_guard'

    def setUp(self):
        fw._PROTECTED_HANDLES.clear()
        fw._LIVE_TERMINALS.clear()
        fw._UNREAD_WORKER_HOSTS.clear()
        self.addCleanup(fw._PROTECTED_HANDLES.clear)
        self.addCleanup(fw._LIVE_TERMINALS.clear)
        self.addCleanup(fw._UNREAD_WORKER_HOSTS.clear)

    def _wt(self, path, branch='refs/heads/u/issue-1', is_main=False, project_id='github:o/r',
            last_act=None, status='in-progress', head='', **extra):
        row = {
            'path': path,
            'branch': branch,
            'isMainWorktree': is_main,
            'isBare': False,
            'isPinned': False,
            'isArchived': False,
            'projectId': project_id,
            'workspaceStatus': status,
            'head': head,
        }
        if last_act is not None:
            row['lastActivityAt'] = last_act
        row.update(extra)
        return row

    def _term(self, handle, title, path, last=None, agent=None, connected=True):
        row = {
            'handle': handle,
            'title': title,
            'worktreePath': path,
            'connected': connected,
            'agentIdentity': agent,
        }
        if last is not None:
            row['lastOutputAt'] = last
        return row

    def _live_row(self, did, handle, path, host=''):
        row = {
            'dispatchId': did,
            'taskId': 'task_' + did,
            'state': 'running',
            'terminal': '' if host else handle,
            'terminalState': 'active',
            'workspace': '' if host else 'ws::' + path,
            '_host': host,
            '_host_read': True,
        }
        if host:
            row['_host_terminal'] = handle
            row['_host_workspace'] = 'ws::' + path
        return row


class OrphanSetupAndShellSweep(_SweepBase):
    """#3230: orphan_terminal_sweep closes idle Setup and worktree-named shell terminals on settled worker worktrees."""

    def test_closes_idle_setup_and_worktree_named_shells_and_preserves_protected_or_active(self):
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}], 'repo_roots': {'o/r': '/srv/main-cfg'}}
        protected_names = [
            '_checks-1', 'spookfish', 'sailfish', 'walk-1', 'slot-2', 'lead-train',
            'muggle-scratch', 'muggle-live', 'muggle-web-9', '_live-check', 'evidence', 'shots', 'wt',
        ]
        local_wts = [
            self._wt('/srv/main', branch='refs/heads/main', is_main=True),
            self._wt('/srv/main-cfg', branch='refs/heads/main', is_main=False),
            self._wt('/w/issue-17994', branch='refs/heads/u/issue-17994'),
            self._wt('/w/verify-3191-2', branch='refs/heads/u/verify-3191-2'),
            self._wt('/w/issue-active-dispatch', branch='refs/heads/u/active'),
            self._wt('/w/issue-active-agent', branch='refs/heads/u/agent'),
            self._wt('/w/issue-busy-worker', branch='refs/heads/u/busy-worker'),
            self._wt('/w/issue-fresh-setup', branch='refs/heads/u/fresh'),
            self._wt('/w/issue-no-age', branch='refs/heads/u/no-age'),
            self._wt('/w/issue-main-branch', branch='refs/heads/main'),
            self._wt('/w/issue-archive-branch', branch='refs/heads/archive/old-1'),
            self._wt('/w/issue-plain-zsh', branch='refs/heads/u/zsh'),
            self._wt('/w/issue-coord', branch='refs/heads/u/coord'),
            self._wt('/w/issue-agent-named', branch='refs/heads/u/agent-named'),
        ] + [self._wt('/w/' + name, branch='refs/heads/u/' + name) for name in protected_names]
        remote_wts = [
            self._wt('/rw/issue-88', branch='refs/heads/u/issue-88'),
        ]
        local_terms = [
            self._term('t_setup_settled', 'Setup', '/w/issue-17994', last=self.IDLE_TERM),
            self._term('t_shell_settled', 'verify-3191-2', '/w/verify-3191-2', last=self.IDLE_TERM),
            self._term('t_main_setup', 'Setup', '/srv/main', last=self.IDLE_TERM),
            self._term('t_main_cfg_setup', 'Setup', '/srv/main-cfg', last=self.IDLE_TERM),
            self._term('t_dispatch_setup', 'Setup', '/w/issue-active-dispatch', last=self.IDLE_TERM),
            self._term('t_agent_live', 'claude', '/w/issue-active-agent', last=self.IDLE_TERM, agent='claude'),
            self._term('t_agent_setup', 'Setup', '/w/issue-active-agent', last=self.IDLE_TERM),
            self._term('t_busy_worker', '#9|fullstack-dev', '/w/issue-busy-worker', last=self.FRESH_TERM),
            self._term('t_busy_worker_setup', 'Setup', '/w/issue-busy-worker', last=self.IDLE_TERM),
            self._term('t_fresh_setup', 'Setup', '/w/issue-fresh-setup', last=self.FRESH_TERM),
            self._term('t_no_age_setup', 'Setup', '/w/issue-no-age', last=None),
            self._term('t_main_branch_setup', 'Setup', '/w/issue-main-branch', last=self.IDLE_TERM),
            self._term('t_archive_branch_setup', 'Setup', '/w/issue-archive-branch', last=self.IDLE_TERM),
            self._term('t_plain_zsh', 'zsh', '/w/issue-plain-zsh', last=self.IDLE_TERM),
            self._term(self.COORD, 'Setup', '/w/issue-coord', last=self.IDLE_TERM),
            self._term('t_agent_named', 'issue-agent-named', '/w/issue-agent-named', last=self.IDLE_TERM, agent='antigravity'),
        ] + [
            self._term('t_prot_' + name, 'Setup', '/w/' + name, last=self.IDLE_TERM)
            for name in protected_names
        ]
        remote_terms = [
            self._term('t_remote_setup', 'Setup', '/rw/issue-88', last=self.IDLE_TERM),
            self._term('t_remote_setup_zh', '初始設定', '/rw/issue-88', last=self.IDLE_TERM),
            self._term('t_remote_shell', 'issue-88', '/rw/issue-88', last=self.IDLE_TERM),
        ]
        rows = [self._live_row('ctx_disp', 't_disp_term', '/w/issue-active-dispatch')]
        fw.protect_pass_terminals(cfg, rows)
        orca = _SweepFakeOrca(
            terminals={'': local_terms, 'host-b': remote_terms},
            worktrees={'': local_wts, 'host-b': remote_wts},
        )
        with unittest.mock.patch.object(fw, 'environment_name_by_id', return_value={'env-b': 'host-b'}):
            closed = fw.orphan_terminal_sweep(cfg, self.NOW, orca, ['', 'host-b'], rows)
        self.assertEqual(sorted(closed), [
            't_remote_setup', 't_remote_setup_zh', 't_remote_shell', 't_setup_settled', 't_shell_settled',
        ])

    def test_fails_closed_when_terminal_worker_or_worktree_list_unreadable(self):
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        terms = {
            '': [self._term('t_local_setup', 'Setup', '/w/issue-1', last=self.IDLE_TERM)],
            'host-b': [self._term('t_remote_setup', 'Setup', '/rw/issue-2', last=self.IDLE_TERM)],
        }
        wts = {
            '': [self._wt('/w/issue-1', branch='refs/heads/u/issue-1')],
            'host-b': [self._wt('/rw/issue-2', branch='refs/heads/u/issue-2')],
        }

        orca_wt_fail = _SweepFakeOrca(terminals=terms, worktrees=wts, fail={('host-b', ('worktree', 'list'))})
        with unittest.mock.patch.object(fw, 'environment_name_by_id', return_value={'env-b': 'host-b'}):
            closed = fw.orphan_terminal_sweep(cfg, self.NOW, orca_wt_fail, ['', 'host-b'], [])
        self.assertEqual(closed, ['t_local_setup'])

        orca_trunc = _SweepFakeOrca(terminals=terms, worktrees=wts, truncated={'host-b'})
        with unittest.mock.patch.object(fw, 'environment_name_by_id', return_value={'env-b': 'host-b'}):
            closed = fw.orphan_terminal_sweep(cfg, self.NOW, orca_trunc, ['', 'host-b'], [])
        self.assertEqual(closed, ['t_local_setup'])

        orca_term_fail = _SweepFakeOrca(terminals=terms, worktrees=wts, fail={('host-b', ('terminal', 'list'))})
        with unittest.mock.patch.object(fw, 'environment_name_by_id', return_value={'env-b': 'host-b'}):
            closed = fw.orphan_terminal_sweep(cfg, self.NOW, orca_term_fail, ['', 'host-b'], [])
        self.assertEqual(closed, ['t_local_setup'])

        orca_unread = _SweepFakeOrca(terminals=terms, worktrees=wts)
        fw._UNREAD_WORKER_HOSTS.add('host-b')
        with unittest.mock.patch.object(fw, 'environment_name_by_id', return_value={'env-b': 'host-b'}):
            closed = fw.orphan_terminal_sweep(cfg, self.NOW, orca_unread, ['', 'host-b'], [])
        self.assertEqual(closed, ['t_local_setup'])

    def test_dry_run_reports_setup_and_shell_without_closing(self):
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        orca = _SweepFakeOrca(
            terminals={'': [self._term('t_setup', 'Setup', '/w/issue-1', last=self.IDLE_TERM)]},
            worktrees={'': [self._wt('/w/issue-1', branch='refs/heads/u/issue-1')]},
        )
        lines = []
        closed = fw.orphan_terminal_sweep(cfg, self.NOW, orca, [''], [], dry_run=lines.append)
        self.assertEqual(closed, [])
        self.assertEqual([c for c in orca.calls if c[:2] == ('terminal', 'close')], [])
        self.assertEqual(len(lines), 1)
        self.assertIn('would close t_setup (Setup)', lines[0])


class FinishedWorktreeSweep(_SweepBase):
    """#3230, #3241: finished_worktree_sweep removes clean, unlocked, merged worker worktrees across all hosts without --force."""

    MERGED_SHA = '1' * 40
    EXTRA_SHA = '2' * 40
    DETACHED_SHA = '3' * 40
    OPEN_SHA = 'e' * 40

    def setUp(self):
        super().setUp()
        self._commit_pr_patcher = unittest.mock.patch.object(fw, 'fetch_commit_prs', return_value=[])
        self._commit_pr_patcher.start()
        self.addCleanup(self._commit_pr_patcher.stop)

    def _safe(self, head=None, in_main=True, dirty=False, locked=False):
        return {'head': head or self.MERGED_SHA, 'in_main': in_main, 'dirty': dirty, 'locked': locked}

    def test_removes_clean_merged_or_ancestor_across_hosts_without_force_and_preserves_unsafe_or_protected(self):
        cfg = {
            'runs': [{'id': 'run_1', 'terminal': self.COORD}],
            'local_host': 'host-a',
            'host_caps': {'host-a': 4, 'host-b': 8},
            'repo_roots': {'o/r': '/srv/main-cfg'},
        }
        old_rh_act = (self.NOW - 25 * 3600) * 1000
        protected_names = [
            '_checks-9', 'spookfish', 'sailfish', 'walk-2', 'slot-1', 'lead-train',
            'muggle-scratch', 'muggle-live', 'muggle-delta-1', '_live-check', 'evidence', 'shots', 'wt',
        ]
        local_wts = [
            self._wt('/srv/main', branch='refs/heads/main', is_main=True, last_act=self.OLD_ACT),
            self._wt('/srv/main-cfg', branch='refs/heads/u/cfg', is_main=False, last_act=self.OLD_ACT),
            self._wt('/w/issue-merged', branch='refs/heads/u/merged', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-closed-in-main', branch='refs/heads/u/closed', head=self.DETACHED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-closed-unmerged', branch='refs/heads/u/closed', head=self.EXTRA_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-post-merge-commit', branch='refs/heads/u/merged', head=self.EXTRA_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-dirty', branch='refs/heads/u/merged', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-completed-unpushed', branch='refs/heads/u/local-only', status='completed', head=self.EXTRA_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-detached-merged', branch='', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-detached-unmerged', branch='', head=self.EXTRA_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-open', branch='refs/heads/u/open', status='completed', last_act=self.OLD_ACT),
            self._wt('/w/issue-detached-open', branch='', head=self.OPEN_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-nopr', branch='refs/heads/u/new-branch', status='in-progress', last_act=self.OLD_ACT),
            self._wt('/w/issue-live-dispatch', branch='refs/heads/u/merged', last_act=self.OLD_ACT),
            self._wt('/w/issue-live-agent', branch='refs/heads/u/merged', last_act=self.OLD_ACT),
            self._wt('/w/issue-coord', branch='refs/heads/u/merged', last_act=self.OLD_ACT),
            self._wt('/w/issue-recent', branch='refs/heads/u/merged', last_act=self.RECENT_ACT),
            self._wt('/w/issue-recent-term', branch='refs/heads/u/merged', last_act=self.OLD_ACT),
            self._wt('/w/issue-recent-pr', branch='refs/heads/u/just-merged', last_act=self.OLD_ACT),
            self._wt('/w/issue-pinned', branch='refs/heads/u/merged', last_act=self.OLD_ACT, isPinned=True),
            self._wt('/w/issue-folder', branch='refs/heads/u/merged', project_id='folder:x', last_act=self.OLD_ACT),
            self._wt('/w/issue-main-br', branch='refs/heads/main', last_act=self.OLD_ACT),
            self._wt('/w/issue-archive-br', branch='refs/heads/archive/save-1', last_act=self.OLD_ACT),
            self._wt('/srv/orca-rh/job-locked', branch='', head=self.MERGED_SHA, last_act=old_rh_act),
            self._wt('/srv/orca-rh/job-too-new', branch='', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/srv/orca-rh/lead-train', branch='', head=self.MERGED_SHA, last_act=old_rh_act),
            self._wt('/srv/orca-rh/job-old-clean', branch='', head=self.MERGED_SHA, last_act=old_rh_act),
        ] + [
            self._wt('/w/' + name, branch='refs/heads/u/merged', last_act=self.OLD_ACT)
            for name in protected_names
        ]
        remote_wts = [
            self._wt('/rw/issue-remote-merged', branch='refs/heads/u/merged', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/rw/verify-77', branch='refs/heads/u/verify-77', status='completed', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/rw/issue-remote-live', branch='refs/heads/u/merged', last_act=self.OLD_ACT),
        ]
        local_terms = [
            self._term('t_idle_setup', 'Setup', '/w/issue-merged', last=self.IDLE_TERM),
            self._term('t_agent', 'claude', '/w/issue-live-agent', last=self.IDLE_TERM, agent='claude'),
            self._term(self.COORD, 'Setup', '/w/issue-coord', last=self.IDLE_TERM),
            self._term('t_recent', 'Setup', '/w/issue-recent-term', last=self.FRESH_TERM),
        ]
        rows = [
            self._live_row('ctx_local', 't_live_local', '/w/issue-live-dispatch'),
            self._live_row('ctx_remote', 't_live_remote', '/rw/issue-remote-live', host='env-b'),
        ]
        fw.protect_pass_terminals(cfg, rows)
        orca = _SweepFakeOrca(
            terminals={'': local_terms, 'host-b': []},
            worktrees={'': local_wts, 'host-b': remote_wts},
        )
        old_iso = fw.datetime.datetime.fromtimestamp(self.NOW - 600, tz=fw.datetime.timezone.utc).isoformat()
        recent_iso = fw.datetime.datetime.fromtimestamp(self.NOW - 60, tz=fw.datetime.timezone.utc).isoformat()
        open_prs = [
            {'number': 1, 'state': 'OPEN', 'headRefName': 'u/open', 'headRefOid': self.OPEN_SHA},
        ]
        all_prs = open_prs + [
            {'number': 2, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            {'number': 3, 'state': 'CLOSED', 'headRefName': 'u/closed', 'headRefOid': self.EXTRA_SHA, 'updatedAt': old_iso},
            {'number': 4, 'state': 'MERGED', 'headRefName': 'u/just-merged', 'headRefOid': '4' * 40, 'updatedAt': recent_iso},
        ]
        safety_by_path = {
            '/w/issue-merged': self._safe(head=self.MERGED_SHA, in_main=False),
            '/w/issue-closed-in-main': self._safe(head=self.DETACHED_SHA, in_main=True),
            '/w/issue-closed-unmerged': self._safe(head=self.EXTRA_SHA, in_main=False),
            '/w/issue-post-merge-commit': self._safe(head=self.EXTRA_SHA, in_main=False),
            '/w/issue-dirty': self._safe(head=self.MERGED_SHA, in_main=True, dirty=True),
            '/w/issue-completed-unpushed': self._safe(head=self.EXTRA_SHA, in_main=False),
            '/w/issue-detached-merged': self._safe(head=self.MERGED_SHA, in_main=False),
            '/w/issue-detached-unmerged': self._safe(head=self.EXTRA_SHA, in_main=False),
            '/srv/orca-rh/job-locked': self._safe(head=self.MERGED_SHA, in_main=True, locked=True),
            '/srv/orca-rh/job-old-clean': self._safe(head=self.MERGED_SHA, in_main=True),
            '/rw/issue-remote-merged': self._safe(head=self.MERGED_SHA, in_main=False),
            '/rw/verify-77': self._safe(head=self.MERGED_SHA, in_main=False),
        }
        state = {}
        with unittest.mock.patch.object(fw, 'environment_name_by_id', return_value={'env-b': 'host-b'}):
            removed = fw.finished_worktree_sweep(
                cfg, state, self.NOW, orca, ['', 'host-b'], rows,
                pr_fetch=lambda _r: all_prs,
                open_pr_fetch=lambda _r: open_prs,
                git_safety=lambda _rpc, _env, paths, _wts: {p: safety_by_path.get(p) for p in paths},
            )
        self.assertEqual(removed, [
            ('', '/w/issue-merged'),
            ('', '/w/issue-closed-in-main'),
            ('', '/w/issue-detached-merged'),
            ('host-b', '/rw/issue-remote-merged'),
            ('host-b', '/rw/verify-77'),
        ])
        rm_calls = [c for c in orca.calls if c[:2] == ('worktree', 'rm')]
        self.assertTrue(rm_calls)
        for call in rm_calls:
            self.assertNotIn('--force', call)
            self.assertIn('--delete-branch', call)
        self.assertIn(('worktree', 'rm', '--worktree', 'path:/w/issue-merged', '--delete-branch'), rm_calls)
        self.assertIn(
            ('worktree', 'rm', '--environment', 'host-b', '--worktree', 'path:/rw/issue-remote-merged',
             '--delete-branch'),
            rm_calls,
        )

    def test_missing_last_activity_waits_for_grace_period_via_state(self):
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        orca = _SweepFakeOrca(
            terminals={'': []},
            worktrees={'': [self._wt('/w/issue-notime', branch='refs/heads/u/merged', last_act=None)]},
        )
        all_prs = [{'number': 2, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA}]
        safety_fn = lambda _rpc, _env, paths, _wts: {p: self._safe() for p in paths}
        state = {}
        first = fw.finished_worktree_sweep(
            cfg, state, self.NOW, orca, [''], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], git_safety=safety_fn,
        )
        self.assertEqual(first, [])
        too_soon = fw.finished_worktree_sweep(
            cfg, state, self.NOW + 299, orca, [''], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], git_safety=safety_fn,
        )
        self.assertEqual(too_soon, [])
        after_grace = fw.finished_worktree_sweep(
            cfg, state, self.NOW + 300, orca, [''], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], git_safety=safety_fn,
        )
        self.assertEqual(after_grace, [('', '/w/issue-notime')])
        self.assertNotIn('::/w/issue-notime', state.get('worktree_sweep_seen', {}))

    def test_fails_closed_when_terminal_worker_worktree_git_probe_or_open_pr_list_unreadable(self):
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        wts = {
            '': [self._wt('/w/issue-1', branch='refs/heads/u/merged', last_act=self.OLD_ACT)],
            'host-b': [self._wt('/rw/issue-2', branch='refs/heads/u/merged', last_act=self.OLD_ACT)],
        }
        all_prs = [{'number': 2, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA}]
        safety_ok = lambda _rpc, _env, paths, _wts: {p: self._safe() for p in paths}

        orca_gh_fail = _SweepFakeOrca(terminals={'': [], 'host-b': []}, worktrees=wts)
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca_gh_fail, ['', 'host-b'], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: None, git_safety=safety_ok,
        )
        self.assertEqual(removed, [])

        many_open = [{'number': i, 'state': 'OPEN', 'headRefName': 'u/other-%d' % i} for i in range(50)]
        orca_gh_trunc = _SweepFakeOrca(terminals={'': [], 'host-b': []}, worktrees=wts)
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca_gh_trunc, ['', 'host-b'], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: many_open, git_safety=safety_ok,
        )
        self.assertEqual(removed, [])

        # Unreadable git safety probe -> zero deletions.
        orca_probe_fail = _SweepFakeOrca(terminals={'': [], 'host-b': []}, worktrees=wts)
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca_probe_fail, ['', 'host-b'], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [],
            git_safety=lambda _rpc, _env, paths, _wts: {p: None for p in paths},
        )
        self.assertEqual(removed, [])

        orca_term_fail = _SweepFakeOrca(
            terminals={'': [], 'host-b': []}, worktrees=wts, fail={('host-b', ('terminal', 'list'))},
        )
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca_term_fail, ['', 'host-b'], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], git_safety=safety_ok,
        )
        self.assertEqual(removed, [('', '/w/issue-1')])

        orca_wt_fail = _SweepFakeOrca(
            terminals={'': [], 'host-b': []}, worktrees=wts, fail={('host-b', ('worktree', 'list'))},
        )
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca_wt_fail, ['', 'host-b'], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], git_safety=safety_ok,
        )
        self.assertEqual(removed, [('', '/w/issue-1')])

        orca_unread = _SweepFakeOrca(terminals={'': [], 'host-b': []}, worktrees=wts)
        fw._UNREAD_WORKER_HOSTS.add('host-b')
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca_unread, ['', 'host-b'], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], git_safety=safety_ok,
        )
        self.assertEqual(removed, [('', '/w/issue-1')])

    def test_dry_run_and_rm_error_resilience(self):
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        wts = {'': [
            self._wt('/w/issue-fail', branch='refs/heads/u/merged', last_act=self.OLD_ACT),
            self._wt('/w/issue-ok', branch='refs/heads/u/merged', last_act=self.OLD_ACT),
        ]}
        all_prs = [{'number': 2, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA}]
        safety_ok = lambda _rpc, _env, paths, _wts: {p: self._safe() for p in paths}
        orca_dry = _SweepFakeOrca(terminals={'': []}, worktrees=wts)
        lines = []
        self.assertEqual(fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca_dry, [''], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], git_safety=safety_ok, dry_run=lines.append,
        ), [])
        self.assertEqual([c for c in orca_dry.calls if c[:2] == ('worktree', 'rm')], [])
        self.assertEqual(len(lines), 2)

        orca_err = _SweepFakeOrca(terminals={'': []}, worktrees=wts, fail={('', 'rm', '/w/issue-fail')})
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca_err, [''], [],
            pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], git_safety=safety_ok,
        )
        self.assertEqual(removed, [('', '/w/issue-ok')])

    def test_local_worktree_git_safety_real_git_repo_and_lock(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / 'repo'
            wt = Path(tmp) / 'wt-1'
            repo.mkdir()
            def git(cwd, *args):
                return subprocess.check_output(['git', '-C', str(cwd), *args], text=True).strip()
            git(repo, 'init', '-q')
            git(repo, 'config', 'user.name', 'Test')
            git(repo, 'config', 'user.email', 'test@example.invalid')
            (repo / 'a.txt').write_text('one\n', encoding='utf-8')
            git(repo, 'add', '.')
            git(repo, 'commit', '-qm', 'base')
            base_sha = git(repo, 'rev-parse', 'HEAD')
            git(repo, 'update-ref', 'refs/remotes/origin/main', base_sha)
            git(repo, 'worktree', 'add', '-q', '-b', 'u/test', str(wt), base_sha)

            # Clean ancestor of origin/main, unlocked.
            clean = fw._local_worktree_git_safety(str(wt))
            self.assertEqual(clean, {
                'locked': False, 'tracked_dirty': False, 'untracked': [],
                'known_leftovers': [], 'other_untracked': [], 'dirty': False,
                'in_main': True, 'head': base_sha,
            })

            # Sibling .lock file (remote-heavy convention).
            lock_path = Path(str(wt) + '.lock')
            lock_path.write_text('123\n', encoding='utf-8')
            self.assertTrue(fw._local_worktree_git_safety(str(wt))['locked'])
            lock_path.unlink()

            # Tracked modification marks tracked_dirty without untracked.
            (wt / 'a.txt').write_text('edited\n', encoding='utf-8')
            tracked_res = fw._local_worktree_git_safety(str(wt))
            self.assertTrue(tracked_res['tracked_dirty'])
            self.assertEqual(tracked_res['untracked'], [])
            self.assertTrue(tracked_res['dirty'])
            (wt / 'a.txt').write_text('one\n', encoding='utf-8')

            # Untracked file marks untracked without tracked_dirty.
            (wt / 'untracked.txt').write_text('wip\n', encoding='utf-8')
            untracked_res = fw._local_worktree_git_safety(str(wt))
            self.assertFalse(untracked_res['tracked_dirty'])
            self.assertEqual(untracked_res['untracked'], ['untracked.txt'])
            self.assertEqual(untracked_res['other_untracked'], ['untracked.txt'])
            self.assertEqual(untracked_res['known_leftovers'], [])
            (wt / 'untracked.txt').unlink()

            # Known test output folder is classified under known_leftovers.
            (wt / 'test-results').mkdir()
            (wt / 'test-results' / 'a.png').write_text('png', encoding='utf-8')
            known_res = fw._local_worktree_git_safety(str(wt))
            self.assertFalse(known_res['tracked_dirty'])
            self.assertEqual(known_res['known_leftovers'], ['test-results'])
            self.assertEqual(known_res['other_untracked'], [])
            (wt / 'test-results' / 'a.png').unlink()
            (wt / 'test-results').rmdir()

            # Unmerged local commit marks in_main=False and returns new head SHA.
            (wt / 'a.txt').write_text('two\n', encoding='utf-8')
            git(wt, 'add', 'a.txt')
            git(wt, 'commit', '-qm', 'local work')
            new_sha = git(wt, 'rev-parse', 'HEAD')
            unmerged = fw._local_worktree_git_safety(str(wt))
            self.assertEqual(unmerged, {
                'locked': False, 'tracked_dirty': False, 'untracked': [],
                'known_leftovers': [], 'other_untracked': [], 'dirty': False,
                'in_main': False, 'head': new_sha,
            })

            # Missing path fails closed (None).
            self.assertIsNone(fw._local_worktree_git_safety(str(Path(tmp) / 'missing')))

    def test_remote_worktrees_git_safety_probe_and_fail_closed(self):
        paths = ['/rw/ok', '/rw/tracked', '/rw/known', '/rw/other', '/rw/locked', '/rw/unknown', '/rw/inconsistent']
        tail = [
            'WTCHK|0|0|0|0|1|%s|EOR' % self.MERGED_SHA,
            'WTCHK|1|0|1|0|1|%s|EOR' % self.MERGED_SHA,
            'WTCHK|2|0|0|1|1|%s|EOR' % self.MERGED_SHA,
            'WTKL|2|test-results|EOR',
            'WTKL|2|web/playwright-report|EOR',
            'WTCHK|3|0|0|1|1|%s|EOR' % self.MERGED_SHA,
            'WTUO|3|src/new.ts|EOR',
            'WTCHK|4|1|0|0|1|%s|EOR' % self.MERGED_SHA,
            'WTCHK|5|0|u|u|0|u|EOR',
            'WTCHK|6|0|0|1|1|%s|EOR' % self.MERGED_SHA,  # ut=1 with no WTKL/WTUO -> fail closed
            fw.PROBE_END_LINE,
        ]
        calls = []

        def fake_rpc(*args):
            calls.append(args)
            if args[:2] == ('terminal', 'create'):
                return {'terminal': {'handle': 'term_probe_1'}}
            if args[:2] == ('terminal', 'read'):
                return {'terminal': {'tail': tail}}
            if args[:2] == ('terminal', 'close'):
                return {'ok': True}
            return {}

        wts = [self._wt('/rw/main', is_main=True)]
        res = fw._remote_worktrees_git_safety(fake_rpc, 'host-b', paths, wts)
        self.assertEqual(res['/rw/ok'], {
            'locked': False, 'tracked_dirty': False, 'untracked': [],
            'known_leftovers': [], 'other_untracked': [], 'dirty': False,
            'in_main': True, 'head': self.MERGED_SHA,
        })
        self.assertTrue(res['/rw/tracked']['tracked_dirty'])
        self.assertEqual(res['/rw/tracked']['untracked'], [])
        self.assertFalse(res['/rw/known']['tracked_dirty'])
        self.assertEqual(res['/rw/known']['known_leftovers'], ['test-results', 'web/playwright-report'])
        self.assertEqual(res['/rw/known']['other_untracked'], [])
        self.assertEqual(res['/rw/other']['other_untracked'], ['src/new.ts'])
        self.assertTrue(res['/rw/locked']['locked'])
        self.assertIsNone(res['/rw/unknown'])
        self.assertIsNone(res['/rw/inconsistent'])
        self.assertTrue(any(c[:2] == ('terminal', 'close') and 'term_probe_1' in c for c in calls))

        # Missing PROBE-END fails closed with empty result.
        self.assertEqual(fw._parse_remote_worktree_safety(tail[:-1], paths), {})

    def test_remote_scripts_execute_cleanly_on_real_git_worktrees(self):
        """Run the actual _REMOTE_WT_SAFETY_PY and _REMOTE_WT_CLEAN_PY payloads against real throwaway git worktrees."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / 'repo'
            wt_clean = Path(tmp) / 'wt-clean'
            wt_keep = Path(tmp) / 'wt-keep'
            repo.mkdir()

            def git(cwd, *args):
                return subprocess.check_output(['git', '-C', str(cwd), *args], text=True).strip()

            git(repo, 'init', '-q')
            git(repo, 'config', 'user.name', 'Test')
            git(repo, 'config', 'user.email', 'test@example.invalid')
            (repo / 'a.txt').write_text('one\n', encoding='utf-8')
            git(repo, 'add', '.')
            git(repo, 'commit', '-qm', 'base')
            base_sha = git(repo, 'rev-parse', 'HEAD')
            git(repo, 'update-ref', 'refs/remotes/origin/main', base_sha)
            git(repo, 'worktree', 'add', '-q', '-b', 'u/r1', str(wt_clean), base_sha)
            git(repo, 'worktree', 'add', '-q', '-b', 'u/r2', str(wt_keep), base_sha)

            (wt_clean / 'test-results').mkdir()
            (wt_clean / 'test-results' / 'a.png').write_text('png', encoding='utf-8')
            (wt_clean / 'web' / 'playwright-report').mkdir(parents=True)
            (wt_clean / 'web' / 'playwright-report' / 'index.html').write_text('<html>', encoding='utf-8')

            (wt_keep / 'test-results').mkdir()
            (wt_keep / 'test-results' / 'keep.png').write_text('png', encoding='utf-8')
            (wt_keep / 'src').mkdir()
            (wt_keep / 'src' / 'new.ts').write_text('x\n', encoding='utf-8')

            paths = [str(wt_clean), str(wt_keep)]
            script_b64 = fw.base64.b64encode(fw._REMOTE_WT_SAFETY_PY.encode('utf-8')).decode('ascii')
            paths_b64 = fw.base64.b64encode(json.dumps(paths).encode('utf-8')).decode('ascii')
            proc = subprocess.run(
                [sys.executable, '-c', 'import base64,sys;exec(base64.b64decode(sys.argv[1]))', script_b64, paths_b64],
                capture_output=True, text=True, check=True,
            )
            parsed = fw._parse_remote_worktree_safety(proc.stdout.splitlines() + [fw.PROBE_END_LINE], paths)
            self.assertEqual(parsed[str(wt_clean)]['known_leftovers'], ['test-results', 'web/playwright-report'])
            self.assertEqual(parsed[str(wt_clean)]['other_untracked'], [])
            self.assertEqual(parsed[str(wt_keep)]['other_untracked'], ['src/new.ts'])

            # Remote clean succeeds on wt_clean and aborts without deleting on wt_keep.
            clean_b64 = fw.base64.b64encode(fw._REMOTE_WT_CLEAN_PY.encode('utf-8')).decode('ascii')
            ok_payload = fw.base64.b64encode(json.dumps({
                'path': str(wt_clean), 'folders': ['test-results', 'web/playwright-report'], 'head': base_sha,
            }).encode('utf-8')).decode('ascii')
            proc_ok = subprocess.run(
                [sys.executable, '-c', 'import base64,sys;exec(base64.b64decode(sys.argv[1]))', clean_b64, ok_payload],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('WTCLEAN|1|ok|EOR', proc_ok.stdout)
            self.assertFalse((wt_clean / 'test-results').exists())
            self.assertFalse((wt_clean / 'web' / 'playwright-report').exists())

            keep_payload = fw.base64.b64encode(json.dumps({
                'path': str(wt_keep), 'folders': ['test-results'], 'head': base_sha,
            }).encode('utf-8')).decode('ascii')
            proc_keep = subprocess.run(
                [sys.executable, '-c', 'import base64,sys;exec(base64.b64decode(sys.argv[1]))', clean_b64, keep_payload],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('WTCLEAN|0|other_untracked|EOR', proc_keep.stdout)
            self.assertTrue((wt_keep / 'test-results' / 'keep.png').exists())
            self.assertTrue((wt_keep / 'src' / 'new.ts').exists())

    def test_fetch_commit_prs_calls_gh_api_and_fails_closed(self):
        self._commit_pr_patcher.stop()
        seen = []
        sha = 'a' * 40

        def ok_run(cmd, **_kw):
            seen.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, stdout='[{"number": 7, "merged_at": "2026-12-28T00:00:00Z"}]', stderr='')

        res = fw.fetch_commit_prs('o/r', sha, run=ok_run)
        self.assertEqual(seen, [['gh', 'api', 'repos/o/r/commits/%s/pulls' % sha]])
        self.assertEqual(res, [{'number': 7, 'merged_at': '2026-12-28T00:00:00Z'}])

        def fail_run(cmd, **_kw):
            raise subprocess.CalledProcessError(1, cmd)

        def not_found_422_run(cmd, **_kw):
            return subprocess.CompletedProcess(
                cmd, 1,
                stdout='{"message":"No commit found for SHA: %s","status":"422"}' % sha,
                stderr='gh: No commit found for SHA: %s (HTTP 422)\n' % sha,
            )

        def server_500_run(cmd, **_kw):
            return subprocess.CompletedProcess(cmd, 1, stdout='{"message":"Server Error","status":"500"}', stderr='gh: HTTP 500\n')

        self.assertEqual(fw.fetch_commit_prs('o/r', sha, run=not_found_422_run), [])
        self.assertIsNone(fw.fetch_commit_prs('o/r', sha, run=server_500_run))
        self.assertIsNone(fw.fetch_commit_prs('o/r', sha, run=fail_run))
        self.assertIsNone(fw.fetch_commit_prs('o/r', 'not-a-sha', run=ok_run))
        self.assertIsNone(fw.fetch_commit_prs('o/r', sha, run=lambda cmd, **_kw: subprocess.CompletedProcess(cmd, 0, stdout='{}', stderr='')))

    def test_unpushed_commit_422_logs_commit_not_merged_while_500_logs_unreadable(self):
        """#3241 review blocker: HTTP 422 'No commit found for SHA' logs commit not merged, not unreadable."""
        self._commit_pr_patcher.stop()
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        old_iso = fw.datetime.datetime.fromtimestamp(self.NOW - 600, tz=fw.datetime.timezone.utc).isoformat()
        unpushed_sha = 'a' * 40
        err_sha = 'b' * 40
        wts = {'': [
            self._wt('/w/unpushed', branch='refs/heads/u/m1', head=unpushed_sha, last_act=self.OLD_ACT),
            self._wt('/w/gh-500', branch='refs/heads/u/m2', head=err_sha, last_act=self.OLD_ACT),
        ]}
        all_prs = [
            {'number': 61, 'state': 'MERGED', 'headRefName': 'u/m1', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            {'number': 62, 'state': 'MERGED', 'headRefName': 'u/m2', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
        ]
        safety = {
            '/w/unpushed': self._safe(head=unpushed_sha, in_main=False),
            '/w/gh-500': self._safe(head=err_sha, in_main=False),
        }

        def fake_gh(cmd, **_kw):
            endpoint = cmd[-1]
            if unpushed_sha in endpoint:
                return subprocess.CompletedProcess(
                    cmd, 1,
                    stdout='{"message":"No commit found for SHA: %s","status":"422"}' % unpushed_sha,
                    stderr='gh: No commit found for SHA: %s (HTTP 422)\n' % unpushed_sha,
                )
            return subprocess.CompletedProcess(cmd, 1, stdout='{"message":"Server Error","status":"500"}', stderr='gh: HTTP 500\n')

        orca = _SweepFakeOrca(terminals={'': []}, worktrees=wts)
        logged = []
        with unittest.mock.patch.object(fw.subprocess, 'run', side_effect=fake_gh), \
                unittest.mock.patch.object(fw, 'log_fleet_watch', side_effect=logged.append):
            removed = fw.finished_worktree_sweep(
                cfg, {}, self.NOW, orca, [''], [],
                pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [],
                git_safety=lambda _rpc, _env, paths, _wts: {p: safety.get(p) for p in paths},
            )
        self.assertEqual(removed, [])
        self.assertTrue(any('/w/unpushed' in l and 'reason=commit not merged' in l for l in logged), logged)
        self.assertTrue(any('/w/gh-500' in l and 'reason=unreadable' in l for l in logged), logged)

    def test_local_clean_aborts_without_deleting_when_tracked_edit_appears_before_clean(self):
        """#3241 review note: _local_clean_known_leftovers re-checks git status and deletes nothing on tracked edit."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / 'repo'
            wt = Path(tmp) / 'wt-edit'
            repo.mkdir()
            def git(cwd, *args):
                return subprocess.check_output(['git', '-C', str(cwd), *args], text=True).strip()
            git(repo, 'init', '-q')
            git(repo, 'config', 'user.name', 'Test')
            git(repo, 'config', 'user.email', 'test@example.invalid')
            (repo / 'a.txt').write_text('one\n', encoding='utf-8')
            git(repo, 'add', '.')
            git(repo, 'commit', '-qm', 'base')
            base_sha = git(repo, 'rev-parse', 'HEAD')
            git(repo, 'update-ref', 'refs/remotes/origin/main', base_sha)
            git(repo, 'worktree', 'add', '-q', '-b', 'u/edit', str(wt), base_sha)
            (wt / 'test-results').mkdir()
            (wt / 'test-results' / 'a.png').write_text('png', encoding='utf-8')

            safety1 = fw._local_worktree_git_safety(str(wt))
            self.assertEqual(safety1['known_leftovers'], ['test-results'])

            # Tracked file modified after Check 1 -> local clean aborts and deletes nothing.
            (wt / 'a.txt').write_text('edited\n', encoding='utf-8')
            self.assertFalse(fw._local_clean_known_leftovers(str(wt), safety1))
            self.assertTrue((wt / 'test-results' / 'a.png').exists())

    def test_dirty_worktree_is_kept(self):
        """Fix round Defect 1: a merged worktree with uncommitted changes is kept and --force is never passed."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        wt_path = '/w/issue-dirty-merged'
        wts = {'': [self._wt(wt_path, branch='refs/heads/u/merged', head=self.MERGED_SHA, last_act=self.OLD_ACT)]}
        all_prs = [{'number': 2, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA}]

        class _DirtyRejectOrca(_SweepFakeOrca):
            def __call__(self, *args):
                if args[:2] == ('worktree', 'rm') and '--force' not in args:
                    self.calls.append(tuple(args))
                    raise fw.OrcaReadError('dirty worktree')
                return super().__call__(*args)

        orca = _DirtyRejectOrca(terminals={'': []}, worktrees=wts)
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca, [''], [],
            pr_fetch=lambda _r: all_prs,
            open_pr_fetch=lambda _r: [],
            git_safety=lambda _rpc, _env, paths, _wts: {p: self._safe(head=self.MERGED_SHA, in_main=True, dirty=True) for p in paths},
        )
        self.assertEqual(removed, [])
        self.assertTrue(any(w['path'] == wt_path for w in orca.worktrees['']))
        rm_calls = [c for c in orca.calls if c[:2] == ('worktree', 'rm')]
        self.assertFalse(any('--force' in c for c in rm_calls))

        # Even if git_safety somehow saw clean right before a dirty write, Orca without --force refuses and keeps it.
        orca2 = _DirtyRejectOrca(terminals={'': []}, worktrees=wts)
        removed2 = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca2, [''], [],
            pr_fetch=lambda _r: all_prs,
            open_pr_fetch=lambda _r: [],
            git_safety=lambda _rpc, _env, paths, _wts: {p: self._safe(head=self.MERGED_SHA, in_main=True, dirty=False) for p in paths},
        )
        self.assertEqual(removed2, [])
        self.assertTrue(any(w['path'] == wt_path for w in orca2.worktrees['']))
        rm_calls2 = [c for c in orca2.calls if c[:2] == ('worktree', 'rm')]
        self.assertEqual(len(rm_calls2), 1)
        self.assertNotIn('--force', rm_calls2[0])

    def test_completed_without_pr_keeps_unmerged_commit(self):
        """Fix round Defect 2a: completed card with no PR and a local unmerged commit is kept."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        orca = _SweepFakeOrca(
            terminals={'': []},
            worktrees={'': [self._wt('/w/local-done', branch='refs/heads/u/local-done', status='completed',
                                     head=self.EXTRA_SHA, last_act=self.OLD_ACT)]},
        )
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca, [''], [],
            pr_fetch=lambda _r: [],
            open_pr_fetch=lambda _r: [],
            git_safety=lambda _rpc, _env, paths, _wts: {p: self._safe(head=self.EXTRA_SHA, in_main=False) for p in paths},
        )
        self.assertEqual(removed, [])

    def test_commit_after_merge_is_kept(self):
        """Fix round Defect 2b: merged PR branch with a newer post-merge commit is kept."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        orca = _SweepFakeOrca(
            terminals={'': []},
            worktrees={'': [self._wt('/w/post-merge', branch='refs/heads/u/merged',
                                     head=self.EXTRA_SHA, last_act=self.OLD_ACT)]},
        )
        all_prs = [{'number': 2, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA}]
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca, [''], [],
            pr_fetch=lambda _r: all_prs,
            open_pr_fetch=lambda _r: [],
            git_safety=lambda _rpc, _env, paths, _wts: {p: self._safe(head=self.EXTRA_SHA, in_main=False) for p in paths},
        )
        self.assertEqual(removed, [])

    def test_detached_unmerged_commit_is_kept(self):
        """Fix round Defect 2c: detached HEAD with its own unmerged commit is kept."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        orca = _SweepFakeOrca(
            terminals={'': []},
            worktrees={'': [self._wt('/w/detached-wip', branch='', head=self.EXTRA_SHA, last_act=self.OLD_ACT)]},
        )
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca, [''], [],
            pr_fetch=lambda _r: [],
            open_pr_fetch=lambda _r: [],
            git_safety=lambda _rpc, _env, paths, _wts: {p: self._safe(head=self.EXTRA_SHA, in_main=False) for p in paths},
        )
        self.assertEqual(removed, [])

    def test_unreadable_commit_proof_is_kept(self):
        """Fix round Defect 2d: unreadable commit proof keeps worktree; in_main and merged PR head proofs remove."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        wts = {'': [
            self._wt('/w/unreadable', branch='refs/heads/u/merged', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/in-main', branch='refs/heads/u/in-main', status='completed', head=self.DETACHED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/squash-merged', branch='refs/heads/u/squash', head=self.MERGED_SHA, last_act=self.OLD_ACT),
        ]}
        all_prs = [
            {'number': 2, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA},
            {'number': 5, 'state': 'MERGED', 'headRefName': 'u/squash', 'headRefOid': self.MERGED_SHA},
        ]
        safety = {
            '/w/unreadable': None,
            '/w/in-main': self._safe(head=self.DETACHED_SHA, in_main=True),
            '/w/squash-merged': self._safe(head=self.MERGED_SHA, in_main=False),
        }
        orca = _SweepFakeOrca(terminals={'': []}, worktrees=wts)
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca, [''], [],
            pr_fetch=lambda _r: all_prs,
            open_pr_fetch=lambda _r: [],
            git_safety=lambda _rpc, _env, paths, _wts: {p: safety.get(p) for p in paths},
        )
        self.assertEqual(removed, [('', '/w/in-main'), ('', '/w/squash-merged')])

    def test_lead_remote_heavy_and_archive_are_kept(self):
        """Fix round Defect 3: orca-rh, lead-*, and archive/* stay even with a commit proven merged."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        wts = {'': [
            self._wt('/home/u/orca-rh/lead-train', branch='', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/home/u/orca-rh/job-1', branch='', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/lead-x', branch='refs/heads/u/merged', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/issue-arch', branch='refs/heads/archive/x', head=self.MERGED_SHA, last_act=self.OLD_ACT),
        ]}
        all_prs = [{'number': 2, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA}]
        orca = _SweepFakeOrca(terminals={'': []}, worktrees=wts)
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca, [''], [],
            pr_fetch=lambda _r: all_prs,
            open_pr_fetch=lambda _r: [],
            git_safety=lambda _rpc, _env, paths, _wts: {p: self._safe(head=self.MERGED_SHA, in_main=True) for p in paths},
        )
        self.assertEqual(removed, [])

    def test_removal_log_names_commit_and_reason(self):
        """Fix round Defect 4: removal log names path, host, branch, full commit SHA, and reason."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        orca = _SweepFakeOrca(
            terminals={'host-b': []},
            worktrees={'host-b': [self._wt('/rw/issue-log', branch='refs/heads/u/merged',
                                           head=self.MERGED_SHA, last_act=self.OLD_ACT)]},
        )
        all_prs = [{'number': 42, 'state': 'MERGED', 'headRefName': 'u/merged', 'headRefOid': self.MERGED_SHA}]
        logged = []
        with unittest.mock.patch.object(fw, 'log_fleet_watch', side_effect=logged.append):
            removed = fw.finished_worktree_sweep(
                cfg, {}, self.NOW, orca, ['host-b'], [],
                pr_fetch=lambda _r: all_prs,
                open_pr_fetch=lambda _r: [],
                git_safety=lambda _rpc, _env, paths, _wts: {p: self._safe(head=self.MERGED_SHA, in_main=False) for p in paths},
            )
        self.assertEqual(removed, [('host-b', '/rw/issue-log')])
        self.assertTrue(any(
            '/rw/issue-log' in line and 'host-b' in line and 'branch=u/merged' in line
            and ('commit=' + self.MERGED_SHA) in line and 'reason=PR #42 MERGED' in line
            for line in logged
        ), logged)

    def test_removes_earlier_commit_of_squash_merged_pr_and_pr_older_than_50(self):
        """#3241 Rule 3: commit-to-PR lookup removes earlier squash-merged commits and PRs outside newest 50."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        first_sha = 'a' * 40
        old_sha = 'b' * 40
        unmerged_sha = 'c' * 40
        err_sha = 'd' * 40
        open_commit_sha = 'f' * 40
        old_iso = fw.datetime.datetime.fromtimestamp(self.NOW - 600, tz=fw.datetime.timezone.utc).isoformat()
        wts = {'': [
            self._wt('/w/earlier-commit', branch='refs/heads/u/squash', head=first_sha, last_act=self.OLD_ACT),
            self._wt('/w/older-than-50', branch='refs/heads/u/old50', status='in-review', head=old_sha, last_act=self.OLD_ACT),
            self._wt('/w/no-merged-pr', branch='refs/heads/u/closed-only', head=unmerged_sha, last_act=self.OLD_ACT),
            self._wt('/w/gh-error', branch='refs/heads/u/gh-err', head=err_sha, last_act=self.OLD_ACT),
            self._wt('/w/open-commit', branch='refs/heads/u/reopened', head=open_commit_sha, last_act=self.OLD_ACT),
            self._wt('/w/fresh-in-main', branch='refs/heads/u/fresh', status='in-progress', head=self.DETACHED_SHA, last_act=self.OLD_ACT),
        ]}
        all_prs = [
            {'number': 10, 'state': 'MERGED', 'headRefName': 'u/squash', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            {'number': 11, 'state': 'MERGED', 'headRefName': 'u/gh-err', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            {'number': 12, 'state': 'CLOSED', 'headRefName': 'u/closed-only', 'headRefOid': unmerged_sha, 'updatedAt': old_iso},
        ]
        safety_by_path = {
            '/w/earlier-commit': self._safe(head=first_sha, in_main=False),
            '/w/older-than-50': self._safe(head=old_sha, in_main=False),
            '/w/no-merged-pr': self._safe(head=unmerged_sha, in_main=False),
            '/w/gh-error': self._safe(head=err_sha, in_main=False),
            '/w/open-commit': self._safe(head=open_commit_sha, in_main=False),
            '/w/fresh-in-main': self._safe(head=self.DETACHED_SHA, in_main=True),
        }
        commit_calls = []

        def fake_commit_prs(repo, sha):
            commit_calls.append((repo, sha))
            if sha == first_sha:
                return [{'number': 10, 'state': 'closed', 'merged_at': old_iso, 'updated_at': old_iso}]
            if sha == old_sha:
                return [{'number': 5, 'state': 'closed', 'merged_at': old_iso, 'updated_at': old_iso}]
            if sha == unmerged_sha:
                return [{'number': 12, 'state': 'closed', 'merged_at': None, 'updated_at': old_iso}]
            if sha == err_sha:
                return None
            if sha == open_commit_sha:
                return [
                    {'number': 8, 'state': 'closed', 'merged_at': old_iso, 'updated_at': old_iso},
                    {'number': 99, 'state': 'open', 'merged_at': None, 'updated_at': old_iso},
                ]
            return []

        orca = _SweepFakeOrca(terminals={'': []}, worktrees=wts)
        removed = fw.finished_worktree_sweep(
            cfg, {}, self.NOW, orca, [''], [],
            pr_fetch=lambda _r: all_prs,
            open_pr_fetch=lambda _r: [],
            commit_pr_fetch=fake_commit_prs,
            git_safety=lambda _rpc, _env, paths, _wts: {p: safety_by_path.get(p) for p in paths},
        )
        self.assertEqual(removed, [('', '/w/earlier-commit'), ('', '/w/older-than-50')])
        self.assertNotIn(('o/r', self.DETACHED_SHA), commit_calls)
        self.assertEqual(len(commit_calls), len(set(commit_calls)))
        for call in [c for c in orca.calls if c[:2] == ('worktree', 'rm')]:
            self.assertNotIn('--force', call)

    def test_removes_known_test_leftovers_and_keeps_unsafe_cases_without_deleting_on_real_git_worktrees(self):
        """#3241 Rules 4-6: real git worktrees with only known test leftovers are removed; unsafe cases keep every file."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        old_iso = fw.datetime.datetime.fromtimestamp(self.NOW - 600, tz=fw.datetime.timezone.utc).isoformat()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / 'repo'
            repo.mkdir()

            def git(cwd, *args):
                return subprocess.check_output(['git', '-C', str(cwd), *args], text=True).strip()

            git(repo, 'init', '-q')
            git(repo, 'config', 'user.name', 'Test')
            git(repo, 'config', 'user.email', 'test@example.invalid')
            (repo / 'a.txt').write_text('one\n', encoding='utf-8')
            git(repo, 'add', '.')
            git(repo, 'commit', '-qm', 'base')
            base_sha = git(repo, 'rev-parse', 'HEAD')
            git(repo, 'update-ref', 'refs/remotes/origin/main', base_sha)

            def make_wt(name, branch, extra_commit=False):
                wt = Path(tmp) / name
                git(repo, 'worktree', 'add', '-q', '-b', branch, str(wt), base_sha)
                if extra_commit:
                    (wt / 'a.txt').write_text(name + '\n', encoding='utf-8')
                    git(wt, 'add', 'a.txt')
                    git(wt, 'commit', '-qm', 'commit ' + name)
                return wt, git(wt, 'rev-parse', 'HEAD')

            wt_ok, sha_ok = make_wt('wt-ok', 'u/ok', extra_commit=True)
            (wt_ok / 'test-results' / 'spec').mkdir(parents=True)
            (wt_ok / 'test-results' / 'spec' / 'fail.png').write_text('png', encoding='utf-8')
            (wt_ok / 'playwright-report').mkdir(parents=True)
            (wt_ok / 'playwright-report' / 'index.html').write_text('<html>', encoding='utf-8')

            wt_web, sha_web = make_wt('wt-web', 'u/web', extra_commit=True)
            (wt_web / 'web' / 'blob-report').mkdir(parents=True)
            (wt_web / 'web' / 'blob-report' / 'r.zip').write_text('zip', encoding='utf-8')
            (wt_web / 'web' / 'coverage').mkdir(parents=True)
            (wt_web / 'web' / 'coverage' / 'lcov.info').write_text('cov', encoding='utf-8')

            wt_tracked, sha_tracked = make_wt('wt-tracked', 'u/tracked', extra_commit=True)
            (wt_tracked / 'a.txt').write_text('modified\n', encoding='utf-8')
            (wt_tracked / 'test-results').mkdir()
            (wt_tracked / 'test-results' / 'keep.png').write_text('png', encoding='utf-8')

            wt_staged, sha_staged = make_wt('wt-staged', 'u/staged', extra_commit=True)
            (wt_staged / 'a.txt').write_text('staged\n', encoding='utf-8')
            git(wt_staged, 'add', 'a.txt')
            (wt_staged / 'test-results').mkdir()
            (wt_staged / 'test-results' / 'keep.png').write_text('png', encoding='utf-8')

            wt_other, sha_other = make_wt('wt-other', 'u/other', extra_commit=True)
            (wt_other / 'src').mkdir()
            (wt_other / 'src' / 'new.ts').write_text('export const x = 1;\n', encoding='utf-8')
            (wt_other / 'test-results').mkdir()
            (wt_other / 'test-results' / 'keep.png').write_text('png', encoding='utf-8')

            wt_unmerged, sha_unmerged = make_wt('wt-unmerged', 'u/unmerged', extra_commit=True)
            (wt_unmerged / 'test-results').mkdir()
            (wt_unmerged / 'test-results' / 'keep.png').write_text('png', encoding='utf-8')

            all_prs = [
                {'number': 20, 'state': 'MERGED', 'headRefName': 'u/ok', 'headRefOid': sha_ok, 'updatedAt': old_iso},
                {'number': 21, 'state': 'MERGED', 'headRefName': 'u/web', 'headRefOid': sha_web, 'updatedAt': old_iso},
                {'number': 22, 'state': 'MERGED', 'headRefName': 'u/tracked', 'headRefOid': sha_tracked, 'updatedAt': old_iso},
                {'number': 23, 'state': 'MERGED', 'headRefName': 'u/staged', 'headRefOid': sha_staged, 'updatedAt': old_iso},
                {'number': 24, 'state': 'MERGED', 'headRefName': 'u/other', 'headRefOid': sha_other, 'updatedAt': old_iso},
                {'number': 25, 'state': 'MERGED', 'headRefName': 'u/unmerged', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            ]
            wts = {'': [
                self._wt(str(wt_ok), branch='refs/heads/u/ok', head=sha_ok, last_act=self.OLD_ACT),
                self._wt(str(wt_web), branch='refs/heads/u/web', head=sha_web, last_act=self.OLD_ACT),
                self._wt(str(wt_tracked), branch='refs/heads/u/tracked', head=sha_tracked, last_act=self.OLD_ACT),
                self._wt(str(wt_staged), branch='refs/heads/u/staged', head=sha_staged, last_act=self.OLD_ACT),
                self._wt(str(wt_other), branch='refs/heads/u/other', head=sha_other, last_act=self.OLD_ACT),
                self._wt(str(wt_unmerged), branch='refs/heads/u/unmerged', head=sha_unmerged, last_act=self.OLD_ACT),
            ]}

            class _RealGitRmOrca(_SweepFakeOrca):
                def __call__(self, *args):
                    if args[:2] == ('worktree', 'rm'):
                        self.calls.append(tuple(args))
                        if '--force' in args:
                            raise AssertionError('--force must never be passed')
                        sel = args[args.index('--worktree') + 1]
                        path = sel[len('path:'):]
                        subprocess.run(['git', '-C', str(repo), 'worktree', 'remove', path], check=True)
                        return {'ok': True}
                    return super().__call__(*args)

            orca = _RealGitRmOrca(terminals={'': []}, worktrees=wts)
            removed = fw.finished_worktree_sweep(
                cfg, {}, self.NOW, orca, [''], [],
                pr_fetch=lambda _r: all_prs,
                open_pr_fetch=lambda _r: [],
                commit_pr_fetch=lambda _r, _s: [],
            )
            self.assertEqual(removed, [('', str(wt_ok)), ('', str(wt_web))])
            self.assertFalse(wt_ok.exists())
            self.assertFalse(wt_web.exists())
            for kept_wt in (wt_tracked, wt_staged, wt_other, wt_unmerged):
                self.assertTrue(kept_wt.exists(), kept_wt)
                self.assertTrue((kept_wt / 'test-results' / 'keep.png').exists(), kept_wt)
            self.assertTrue((wt_other / 'src' / 'new.ts').exists())

    def test_file_appearing_between_two_checks_keeps_worktree(self):
        """#3241 Acceptance: a file appearing between the two safety checks keeps the worktree."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        old_iso = fw.datetime.datetime.fromtimestamp(self.NOW - 600, tz=fw.datetime.timezone.utc).isoformat()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / 'repo'
            wt = Path(tmp) / 'wt-race'
            repo.mkdir()

            def git(cwd, *args):
                return subprocess.check_output(['git', '-C', str(cwd), *args], text=True).strip()

            git(repo, 'init', '-q')
            git(repo, 'config', 'user.name', 'Test')
            git(repo, 'config', 'user.email', 'test@example.invalid')
            (repo / 'a.txt').write_text('one\n', encoding='utf-8')
            git(repo, 'add', '.')
            git(repo, 'commit', '-qm', 'base')
            base_sha = git(repo, 'rev-parse', 'HEAD')
            git(repo, 'update-ref', 'refs/remotes/origin/main', base_sha)
            git(repo, 'worktree', 'add', '-q', '-b', 'u/race', str(wt), base_sha)
            (wt / 'test-results').mkdir()
            (wt / 'test-results' / 'old.png').write_text('png', encoding='utf-8')

            all_prs = [{'number': 30, 'state': 'MERGED', 'headRefName': 'u/race', 'headRefOid': base_sha, 'updatedAt': old_iso}]
            orca = _SweepFakeOrca(
                terminals={'': []},
                worktrees={'': [self._wt(str(wt), branch='refs/heads/u/race', head=base_sha, last_act=self.OLD_ACT)]},
            )
            real_clean = fw._clean_worktree_known_leftovers

            def clean_then_write(*args):
                ok = real_clean(*args)
                (wt / 'src').mkdir(exist_ok=True)
                (wt / 'src' / 'appeared.ts').write_text('new\n', encoding='utf-8')
                return ok

            removed = fw.finished_worktree_sweep(
                cfg, {}, self.NOW, orca, [''], [],
                pr_fetch=lambda _r: all_prs,
                open_pr_fetch=lambda _r: [],
                commit_pr_fetch=lambda _r, _s: [],
                clean_leftovers=clean_then_write,
            )
            self.assertEqual(removed, [])
            self.assertTrue((wt / 'src' / 'appeared.ts').exists())
            self.assertEqual([c for c in orca.calls if c[:2] == ('worktree', 'rm')], [])

            # Even a new file inside test-results/ appearing between Check 1 and Check 2 keeps the worktree.
            (wt / 'src' / 'appeared.ts').unlink()
            (wt / 'src').rmdir()
            (wt / 'test-results').mkdir(exist_ok=True)
            (wt / 'test-results' / 'old.png').write_text('png', encoding='utf-8')

            def clean_then_write_known(*args):
                ok = real_clean(*args)
                (wt / 'test-results').mkdir(exist_ok=True)
                (wt / 'test-results' / 'new.png').write_text('png2', encoding='utf-8')
                return ok

            removed2 = fw.finished_worktree_sweep(
                cfg, {}, self.NOW, orca, [''], [],
                pr_fetch=lambda _r: all_prs,
                open_pr_fetch=lambda _r: [],
                commit_pr_fetch=lambda _r, _s: [],
                clean_leftovers=clean_then_write_known,
            )
            self.assertEqual(removed2, [])
            self.assertTrue((wt / 'test-results' / 'new.png').exists())
            self.assertEqual([c for c in orca.calls if c[:2] == ('worktree', 'rm')], [])

    def test_skipped_merged_pr_worktree_logs_reason_once_until_reason_changes(self):
        """#3241 Rule 7: each skipped merged-PR worktree logs one line with path and reason, and repeats only when reason changes."""
        cfg = {'runs': [{'id': 'run_1', 'terminal': self.COORD}]}
        fw.protect_pass_terminals(cfg, [])
        old_iso = fw.datetime.datetime.fromtimestamp(self.NOW - 600, tz=fw.datetime.timezone.utc).isoformat()
        wts = {'': [
            self._wt('/w/skip-changed', branch='refs/heads/u/m1', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/skip-untracked', branch='refs/heads/u/m2', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/skip-unmerged', branch='refs/heads/u/m3', head=self.EXTRA_SHA, last_act=self.OLD_ACT),
            self._wt('/w/skip-locked', branch='refs/heads/u/m4', head=self.MERGED_SHA, last_act=self.OLD_ACT),
            self._wt('/w/skip-unreadable', branch='refs/heads/u/m5', head=self.MERGED_SHA, last_act=self.OLD_ACT),
        ]}
        all_prs = [
            {'number': 41, 'state': 'MERGED', 'headRefName': 'u/m1', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            {'number': 42, 'state': 'MERGED', 'headRefName': 'u/m2', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            {'number': 43, 'state': 'MERGED', 'headRefName': 'u/m3', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            {'number': 44, 'state': 'MERGED', 'headRefName': 'u/m4', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
            {'number': 45, 'state': 'MERGED', 'headRefName': 'u/m5', 'headRefOid': self.MERGED_SHA, 'updatedAt': old_iso},
        ]
        safety = {
            '/w/skip-changed': {'head': self.MERGED_SHA, 'in_main': False, 'locked': False, 'tracked_dirty': True, 'untracked': []},
            '/w/skip-untracked': {'head': self.MERGED_SHA, 'in_main': False, 'locked': False, 'tracked_dirty': False, 'untracked': ['src/new.ts']},
            '/w/skip-unmerged': {'head': self.EXTRA_SHA, 'in_main': False, 'locked': False, 'tracked_dirty': False, 'untracked': []},
            '/w/skip-locked': {'head': self.MERGED_SHA, 'in_main': False, 'locked': True, 'tracked_dirty': False, 'untracked': []},
            '/w/skip-unreadable': None,
        }
        state = {}
        orca = _SweepFakeOrca(terminals={'': []}, worktrees=wts)
        logged = []
        with unittest.mock.patch.object(fw, 'log_fleet_watch', side_effect=logged.append):
            fw.finished_worktree_sweep(
                cfg, state, self.NOW, orca, [''], [],
                pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], commit_pr_fetch=lambda _r, _s: [],
                git_safety=lambda _rpc, _env, paths, _wts: {p: safety.get(p) for p in paths},
            )
            self.assertEqual(len(logged), 5, logged)
            self.assertTrue(any('/w/skip-changed' in l and 'changed file' in l for l in logged), logged)
            self.assertTrue(any('/w/skip-untracked' in l and 'src/new.ts' in l for l in logged), logged)
            self.assertTrue(any('/w/skip-unmerged' in l and 'commit not merged' in l for l in logged), logged)
            self.assertTrue(any('/w/skip-locked' in l and 'locked' in l for l in logged), logged)
            self.assertTrue(any('/w/skip-unreadable' in l and 'unreadable' in l for l in logged), logged)

            # Pass 2 with identical state -> no repeats
            logged.clear()
            fw.finished_worktree_sweep(
                cfg, state, self.NOW + 300, orca, [''], [],
                pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], commit_pr_fetch=lambda _r, _s: [],
                git_safety=lambda _rpc, _env, paths, _wts: {p: safety.get(p) for p in paths},
            )
            self.assertEqual(logged, [])

            # Pass 3: reason changes for /w/skip-untracked -> logs once with new reason
            safety['/w/skip-untracked'] = {'head': self.MERGED_SHA, 'in_main': False, 'locked': False, 'tracked_dirty': True, 'untracked': []}
            fw.finished_worktree_sweep(
                cfg, state, self.NOW + 600, orca, [''], [],
                pr_fetch=lambda _r: all_prs, open_pr_fetch=lambda _r: [], commit_pr_fetch=lambda _r, _s: [],
                git_safety=lambda _rpc, _env, paths, _wts: {p: safety.get(p) for p in paths},
            )
            self.assertEqual(len(logged), 1, logged)
            self.assertIn('/w/skip-untracked', logged[0])
            self.assertIn('changed file', logged[0])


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

            def fake_agy_probe(*_a, **_kw):
                events.append(('agy_probe',))
                return []

            def fake_claude_probe(*_a, **_kw):
                events.append(('claude_health_probe',))
                return []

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
                unittest.mock.patch.object(fw, 'agy_probe_notices', side_effect=fake_agy_probe),
                unittest.mock.patch.object(fw, 'claude_health_probe_notices', side_effect=fake_claude_probe),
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
            agy_idx = next(i for i, e in enumerate(events) if e == ('agy_probe',))
            claude_idx = next(i for i, e in enumerate(events) if e == ('claude_health_probe',))
            start_idx = next(i for i, e in enumerate(events) if e and e[0] == 'bash')
            self.assertLess(read_idx, reconcile_idx)
            self.assertLess(reconcile_idx, agy_idx)
            self.assertLess(reconcile_idx, claude_idx)
            self.assertLess(agy_idx, start_idx)
            self.assertLess(claude_idx, start_idx)
            self.assertTrue(events[start_idx][1].endswith('start-remote-worker.sh'), events[start_idx])
            self.assertIn('--on', events[start_idx])
            self.assertIn(('terminal', 'read', '--terminal', 'term_rem_1', '--screen', '--environment', 'env_remote1'), events)
            doc = json.loads(pauses.read_text(encoding='utf-8'))
            self.assertEqual(doc['pauses'][0]['provider'], 'claude/fable')
            self.assertEqual(doc['pauses'][0]['scope'], 'fleet')
            self.assertEqual(sum(1 for e in events if e and e[0] == 'bash'), 1)
            self.assertEqual(sum(1 for e in events if e[:2] == ('orchestration', 'worker-release')), 1)

    def test_gap_a_remote_restart_uses_start_remote_worker_with_on_host_and_local_uses_worker_startup(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            cfg = {
                'runs': [{'id': 'run_1', 'terminal': 'term_coord'}],
                'issue_scan': {'from_terminal': 'term_coord'},
                'host_caps': {'local': 2, 'host-b': 2},
            }
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")

            remote_worker = self._worker(
                did='ctx_rem_a', task_id='task_rem_a', title='#7|secops-finops', terminal='term_rem_a',
            )
            remote_worker['_host'] = 'host-b'
            remote_worker['_host_workspace'] = '/remote/wt-fable'
            remote_worker['projection']['host'] = {'kind': 'remote', 'id': 'host-b'}
            remote_starts = []
            local_starts = []
            fw.begin_pass_counts()
            try:
                res_remote = fw.claude_model_limit_watch(
                    cfg, [remote_worker], state={}, now=self.NOW,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *_a: {'ok': True},
                    pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=lambda cmd: remote_starts.append(cmd) or {'dispatchId': 'ctx_rem_backup'},
                    pauses_path=pauses,
                )
                self.assertEqual(len(res_remote['restarted']), 1)
                self.assertEqual(len(remote_starts), 1)
                self.assertEqual(fw.pass_host_started('host-b', cfg), 1)
                rcmd = remote_starts[0]
                self.assertEqual(rcmd[0], 'bash')
                self.assertTrue(rcmd[1].endswith('start-remote-worker.sh'), rcmd)
                self.assertIn('--on', rcmd)
                self.assertEqual(rcmd[rcmd.index('--on') + 1], 'host-b')
                self.assertEqual(rcmd[rcmd.index('--run') + 1], 'run_1')
                self.assertEqual(rcmd[rcmd.index('--task') + 1], 'task_rem_a')
                self.assertEqual(rcmd[rcmd.index('--retry-of') + 1], 'ctx_rem_a')
                self.assertEqual(rcmd[rcmd.index('--worktree') + 1], 'path:/remote/wt-fable')
                self.assertEqual(rcmd[rcmd.index('--agent') + 1], 'claude')
                self.assertEqual(rcmd[rcmd.index('--model') + 1], 'opus')
                self.assertEqual(rcmd[rcmd.index('--from') + 1], 'term_coord')

                local_worker = self._worker(
                    did='ctx_loc_a', task_id='task_loc_a', title='#7|secops-finops', terminal='term_loc_a',
                )
                res_local = fw.claude_model_limit_watch(
                    cfg, [local_worker], state={}, now=self.NOW,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *_a: {'ok': True},
                    pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=lambda cmd: local_starts.append(cmd) or {'dispatchId': 'ctx_loc_backup'},
                    pauses_path=pauses,
                )
                self.assertEqual(len(res_local['restarted']), 1)
                self.assertEqual(len(local_starts), 1)
                self.assertEqual(fw.pass_host_started('', cfg), 1)
                lcmd = local_starts[0]
                self.assertEqual(lcmd[0], 'bash')
                self.assertTrue(lcmd[1].endswith('worker-startup.sh'), lcmd)
                self.assertNotIn('--on', lcmd)
                self.assertEqual(lcmd[lcmd.index('--retry-of') + 1], 'ctx_loc_a')
            finally:
                fw._PASS = None

    def test_gap_b_rejected_worker_done_missing_from_list_reads_before_close_pauses_and_restarts(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            cfg = {
                'runs': [{'id': 'run_1', 'terminal': 'term_coord'}],
                'issue_scan': {'from_terminal': 'term_coord'},
                'host_caps': {'local': 2, 'host-b': 2},
            }
            rejected_msg = {
                'id': 'msg_rej_1',
                'type': 'worker_done',
                'body': 'Orca rejected this worker_done: worker_done references unknown dispatch',
                'payload': {
                    'dispatchId': 'ctx_rej_fable',
                    'outcome': 'failed',
                    '_orcaLifecycleRejection': {'code': 'unknown_dispatch'},
                },
            }
            shown_row = {
                'dispatchId': 'ctx_rej_fable',
                'taskId': 'task_rej_1',
                'runId': 'run_1',
                'state': 'failed',
                'status': 'failed',
                'terminal': 'term_rej_1',
                'terminalState': 'active',
                '_task_title': '#7|secops-finops',
                'server': {'name': 'host-b'},
                'resource': {'worktreeId': 'path:/remote/wt-rej'},
                'projection': {
                    'provider': {'id': 'claude', 'model': 'claude-fable-5-2-high'},
                    'host': {'kind': 'remote', 'id': 'host-b'},
                    'workspace': {'id': 'path:/remote/wt-rej'},
                },
            }
            events = []
            released = set()
            starts = []

            def fake_rpc(*args):
                events.append(args)
                if args[:2] == ('orchestration', 'worker-show'):
                    return {'worker': dict(shown_row)}
                if args[:2] == ('terminal', 'read'):
                    if 'ctx_rej_fable' in released:
                        raise fw.OrcaReadError('terminal_not_found')
                    return {'terminal': {'tail': ["You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)"]}}
                if args[:2] == ('orchestration', 'worker-release'):
                    released.add(args[args.index('--dispatch') + 1])
                    return {'ok': True}
                return {'ok': True}

            state = {}
            workers = []
            with unittest.mock.patch.dict(os.environ, {'USAGE_GATE_RUNTIME_PAUSES': str(pauses)}, clear=False):
                fw.reconcile_remote_completions(cfg, state, workers, [rejected_msg], fake_rpc)
                self.assertTrue(pauses.exists(), 'expected claude/fable pause before remote close')
                doc = json.loads(pauses.read_text(encoding='utf-8'))
                self.assertEqual(doc['pauses'][0]['provider'], 'claude/fable')
                self.assertEqual(doc['pauses'][0]['scope'], 'fleet')

                summary = fw.claude_model_limit_watch(
                    cfg, [], state=state, now=self.NOW + 60,
                    rpc_call=fake_rpc,
                    pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_rej_backup'},
                    pauses_path=pauses,
                )

            read_indices = [i for i, e in enumerate(events) if e[:2] == ('terminal', 'read')]
            release_indices = [i for i, e in enumerate(events) if e[:2] == ('orchestration', 'worker-release')]
            self.assertTrue(read_indices, events)
            self.assertTrue(release_indices, events)
            self.assertLess(read_indices[0], release_indices[0], events)
            self.assertEqual(len(starts), 1)
            self.assertTrue(starts[0][1].endswith('start-remote-worker.sh'), starts[0])
            self.assertEqual(starts[0][starts[0].index('--on') + 1], 'host-b')
            self.assertEqual(len(summary['restarted']), 1)

    def test_gap_d_three_deferrals_escalate_with_real_reason_and_unblock_verifier_and_remote_release(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            cfg = {
                'runs': [{'id': 'run_1', 'terminal': 'term_coord'}],
                'issue_scan': {'from_terminal': 'term_coord'},
                'host_caps': {'local': 2, 'host-b': 2},
            }
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            verifier = self._worker(
                did='ctx_ver_d1', task_id='task_ver_d1', title='#7|qa-sdet', terminal='term_ver_d1',
            )
            verifier['_host'] = 'host-b'
            verifier['projection']['host'] = {'kind': 'remote', 'id': 'host-b'}
            state = {
                'own_dispatches': {
                    'ctx_ver_d1': {'kind': 'verifier', 'repo': REPO, 'pr': 7, 'head': HEAD},
                },
            }
            starts = []

            def fail_pick_via_subprocess(role, **kw):
                return fw.pick_role(
                    role,
                    run=lambda cmd, **_k: subprocess.CompletedProcess(cmd, 4, stdout='{}', stderr='unknown'),
                    **kw,
                )

            s1 = fw.claude_model_limit_watch(
                cfg, [verifier], state=state, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=fail_pick_via_subprocess,
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(len(s1['deferred']), 1)
            self.assertEqual(s1['notices'], [])
            self.assertEqual(fw.dead_verifier(state, [verifier], REPO, 7, HEAD), ('', None))

            s2 = fw.claude_model_limit_watch(
                cfg, [verifier], state=state, now=self.NOW + 60,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=fail_pick_via_subprocess,
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(len(s2['deferred']), 1)
            self.assertEqual(s2['notices'], [])

            s3 = fw.claude_model_limit_watch(
                cfg, [verifier], state=state, now=self.NOW + 120,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=fail_pick_via_subprocess,
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(starts, [])
            self.assertEqual(s3['deferred'], [])
            self.assertEqual(len(s3['notices']), 1)
            self.assertIsInstance(s3['notices'][0], fw.Urgent)
            self.assertIn('pick_rc_4', s3['notices'][0])
            self.assertNotIn('no backup model available', s3['notices'][0])
            self.assertNotIn('ctx_ver_d1', state['claude_model_limit_deferred'])

            # Pass 4 does nothing
            s4 = fw.claude_model_limit_watch(
                cfg, [verifier], state=state, now=self.NOW + 180,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=fail_pick_via_subprocess,
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(s4, {'paused': [], 'restarted': [], 'blocked': [], 'deferred': [], 'notices': []})

            # dead_verifier returns the verifier dispatch again, and reconcile_remote_completions releases it
            self.assertEqual(fw.dead_verifier(state, [verifier], REPO, 7, HEAD), ('ctx_ver_d1', verifier))
            rel_calls = []
            rec_notices = fw.reconcile_remote_completions(
                cfg, state, [verifier], [], lambda *a: rel_calls.append(a) or {'ok': True},
            )
            self.assertTrue(any(c[:2] == ('orchestration', 'worker-release') for c in rel_calls), rel_calls)
            self.assertEqual(len(rec_notices), 1)

    def test_gap_d_worker_leaves_list_after_first_deferral_escalates_on_third_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            cfg = {
                'runs': [{'id': 'run_1', 'terminal': 'term_coord'}],
                'issue_scan': {'from_terminal': 'term_coord'},
                'host_caps': {'local': 2, 'host-b': 2},
            }
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            worker = self._worker(
                did='ctx_gone_d2', task_id='task_gone_d2', title='#7|secops-finops', terminal='term_gone_d2',
            )
            worker['_host'] = 'host-b'
            worker['projection']['host'] = {'kind': 'remote', 'id': 'host-b'}
            state = {'own_dispatches': {'ctx_gone_d2': {'kind': 'secops'}}}

            def timeout_pick(role, **kw):
                def _timeout(cmd, **_k):
                    raise subprocess.TimeoutExpired(cmd, 60)
                return fw.pick_role(role, run=_timeout, **kw)

            s1 = fw.claude_model_limit_watch(
                cfg, [worker], state=state, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=timeout_pick,
                run_restart=lambda _cmd: {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(len(s1['deferred']), 1)
            self.assertEqual(s1['notices'], [])

            # Worker leaves the list on passes 2 and 3
            s2 = fw.claude_model_limit_watch(
                cfg, [], state=state, now=self.NOW + 60,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=timeout_pick,
                run_restart=lambda _cmd: {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(len(s2['deferred']), 1)
            self.assertEqual(s2['notices'], [])

            s3 = fw.claude_model_limit_watch(
                cfg, [], state=state, now=self.NOW + 120,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=timeout_pick,
                run_restart=lambda _cmd: {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(s3['deferred'], [])
            self.assertEqual(len(s3['notices']), 1)
            self.assertIsInstance(s3['notices'][0], fw.Urgent)
            self.assertIn('pick_unavailable', s3['notices'][0])
            self.assertNotIn('no backup model available', s3['notices'][0])
            self.assertNotIn('ctx_gone_d2', state['claude_model_limit_deferred'])
            self.assertFalse(state['own_dispatches']['ctx_gone_d2'].get('startup_handled'))

            # Pass 4 does nothing
            s4 = fw.claude_model_limit_watch(
                cfg, [], state=state, now=self.NOW + 180,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=timeout_pick,
                run_restart=lambda _cmd: {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(s4, {'paused': [], 'restarted': [], 'blocked': [], 'deferred': [], 'notices': []})

    def test_gap_d_worker_leaves_list_and_restarts_from_saved_record_plus_mixed_deferrals(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            cfg = {
                'runs': [{'id': 'run_1', 'terminal': 'term_coord'}],
                'issue_scan': {'from_terminal': 'term_coord'},
                'host_caps': {'local': 2, 'host-b': 2},
            }
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            worker = self._worker(
                did='ctx_gone_rec', task_id='task_gone_rec', title='#7|secops-finops', terminal='term_gone_rec',
            )
            worker['_host'] = 'host-b'
            worker['_host_workspace'] = '/remote/wt-gone-rec'
            worker['projection']['host'] = {'kind': 'remote', 'id': 'host-b'}
            state = {}

            def unreadable_pick(role, **kw):
                return fw.pick_role(
                    role,
                    run=lambda cmd, **_k: subprocess.CompletedProcess(cmd, 0, stdout='not-json', stderr=''),
                    **kw,
                )

            s1 = fw.claude_model_limit_watch(
                cfg, [worker], state=state, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=unreadable_pick,
                run_restart=lambda _cmd: {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(s1['deferred'][0]['reason'], 'pick_unavailable')

            # Worker leaves the list, pick recovers on pass 2 -> restarts from saved record on host-b
            starts = []
            s2 = fw.claude_model_limit_watch(
                cfg, [], state=state, now=self.NOW + 60,
                rpc_call=lambda *_a: {'ok': True},
                pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_gone_backup'},
                pauses_path=pauses,
            )
            self.assertEqual(len(s2['restarted']), 1)
            self.assertEqual(len(starts), 1)
            self.assertTrue(starts[0][1].endswith('start-remote-worker.sh'), starts[0])
            self.assertEqual(starts[0][starts[0].index('--on') + 1], 'host-b')
            self.assertEqual(starts[0][starts[0].index('--worktree') + 1], 'path:/remote/wt-gone-rec')

            # Mixed deferrals (unreadable pick, start rc 3, deadline) escalate on pass 3 with last real reason
            mixed_worker = self._worker(did='ctx_mixed', task_id='task_mixed', title='#7|qa-sdet')
            mstate = {
                'own_dispatches': {
                    'ctx_mixed': {
                        'kind': 'verifier', 'repo': REPO, 'pr': 8, 'head': HEAD,
                        'avoid_family': 'gemini', 'builder_agent': 'antigravity', 'builder_model': 'gemini-4-neon-high',
                    },
                },
            }
            m1 = fw.claude_model_limit_watch(
                cfg, [mixed_worker], state=mstate, now=self.NOW,
                read=lambda _t, _e: screen, rpc_call=lambda *_a: {'ok': True},
                pick=unreadable_pick, run_restart=lambda _c: 0, pauses_path=pauses,
            )
            self.assertEqual(m1['deferred'][0]['reason'], 'pick_unavailable')
            m2 = fw.claude_model_limit_watch(
                cfg, [mixed_worker], state=mstate, now=self.NOW + 60,
                read=lambda _t, _e: screen, rpc_call=lambda *_a: {'ok': True},
                pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                run_restart=lambda _c: 3, pauses_path=pauses,
            )
            self.assertEqual(m2['deferred'][0]['reason'], 'start_rc_3')
            with unittest.mock.patch.object(fw, 'start_fits_pass', return_value=False):
                m3 = fw.claude_model_limit_watch(
                    cfg, [mixed_worker], state=mstate, now=self.NOW + 120,
                    read=lambda _t, _e: screen, rpc_call=lambda *_a: {'ok': True},
                    pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                    run_restart=lambda _c: {'dispatchId': 'ctx_never'}, pauses_path=pauses,
                )
            self.assertEqual(len(m3['notices']), 1)
            self.assertIn('deadline', m3['notices'][0])
            self.assertNotIn('no backup model available', m3['notices'][0])
            self.assertEqual(fw.dead_verifier(mstate, [mixed_worker], REPO, 8, HEAD), ('ctx_mixed', mixed_worker))

    def test_defect_1a_five_failover_endings_clear_startup_handled_for_verifier_only(self):
        screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
        endings = (
            'pause-write-failed',
            'no-backup',
            'no-start-args',
            'start-exception-rc-1',
            'start-rc-1',
        )

        def run_ending(ending, kind, tmp):
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            did = 'ctx_e_%s_%s' % (ending.replace('-', '_'), kind)
            title = '#7|qa-sdet' if kind == 'verifier' else '#7|secops-finops'
            task_id = '' if ending == 'no-start-args' else 'task_' + did
            worker = self._worker(did=did, task_id=task_id, title=title, terminal='term_' + did)
            if ending == 'no-start-args':
                worker['resource'] = {}
                worker['projection'].pop('workspace', None)
            row = {'kind': kind, 'repo': REPO, 'pr': 7, 'head': HEAD}
            if kind == 'verifier':
                row.update(avoid_family='gemini', builder_agent='antigravity', builder_model='gemini-4-neon-high')
            state = {'own_dispatches': {did: row}}
            pick_fn = lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}
            if ending == 'no-backup':
                pick_fn = lambda _r, **_kw: {'selected': None, '_returncode': 3}

            def restart_fn(cmd):
                if ending == 'start-exception-rc-1':
                    err = fw.OrcaReadError('orca CLI failed')
                    err.__cause__ = subprocess.CalledProcessError(1, cmd, '', 'preflight failed')
                    raise err
                if ending == 'start-rc-1':
                    return 1
                return {'dispatchId': 'ctx_never'}

            pause_ctx = (
                unittest.mock.patch.object(fw, 'write_claude_model_runtime_pause', return_value={'ok': False, 'error': 'disk_full'})
                if ending == 'pause-write-failed'
                else fw.contextlib.nullcontext()
            )
            with pause_ctx:
                summary = fw.claude_model_limit_watch(
                    self._config(), [worker], state=state, now=self.NOW,
                    read=lambda _t, _e: screen,
                    rpc_call=lambda *_a: {'ok': True},
                    pick=pick_fn,
                    run_restart=restart_fn,
                    pauses_path=pauses,
                )
            return did, worker, state, summary

        for ending in endings:
            with self.subTest(ending=ending, kind='verifier'), tempfile.TemporaryDirectory() as tmp:
                did, worker, state, summary = run_ending(ending, 'verifier', tmp)
                self.assertEqual(state['claude_model_limit_deferred'], {})
                self.assertEqual(fw.dead_verifier(state, [worker], REPO, 7, HEAD), (did, worker))
                self.assertEqual(len(summary['notices']), 1)
                self.assertIsInstance(summary['notices'][0], fw.Urgent)
                self.assertIn('%s#7' % REPO, summary['notices'][0])
                self.assertIn('normal verifier replacement', summary['notices'][0])
            with self.subTest(ending=ending, kind='secops'), tempfile.TemporaryDirectory() as tmp:
                did, _worker, state, summary = run_ending(ending, 'secops', tmp)
                self.assertEqual(state['claude_model_limit_deferred'], {})
                self.assertTrue(state['own_dispatches'][did].get('startup_handled'))
                self.assertEqual(len(summary['notices']), 1)
                self.assertIsInstance(summary['notices'][0], fw.Urgent)
                self.assertIn('%s#7' % REPO, summary['notices'][0])
                self.assertNotIn('normal verifier replacement', summary['notices'][0])

    def test_defect_1b_babysit_pass_replaces_verifier_after_no_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            pr = Sticky().pr(head=NEW)
            pr['body'] = '## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=antigravity model=gemini-4-neon-high'
            config = {
                'runs': [{'id': 'run_1', 'terminal': 'term_coord'}],
                'issue_scan': {'run': 'run_1', 'startup': '/bin/true', 'from_terminal': 'term_coord', 'repo_roots': {REPO: tmp}},
                'babysit': {'repos': [REPO], 'startup': '/bin/true'},
            }
            state = {}
            started = []

            def start_worker(cmd):
                did = 'ctx_ver_%d' % (len(started) + 1)
                started.append((did, cmd))
                return fw.BabysitStartResult(0, '', did)

            fw.babysit_pass(
                config, state, [], pr_fetch=lambda _repo: [pr], start_worker=start_worker,
                pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'fable', 'eligible': True}},
                owner_check=lambda _pr: None, release_worker=lambda _row: 'closed',
                pr_state_fetch=lambda _repo: [pr], now=self.NOW,
            )
            self.assertEqual(len(started), 1)
            first_did = started[0][0]
            self.assertEqual(state['own_dispatches'][first_did]['builder_agent'], 'antigravity')
            self.assertEqual(state['own_dispatches'][first_did]['builder_model'], 'gemini-4-neon-high')

            dead_first = self._worker(
                did=first_did, task_id='task_ver_1', title='#7|qa-sdet',
                agent='claude', model='claude-fable-5-2-high', terminal='term_ver_1',
            )
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            failover = fw.claude_model_limit_watch(
                config, [dead_first], state=state, now=self.NOW + 30,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=lambda _r, **_kw: {'selected': None, '_returncode': 3},
                run_restart=lambda _cmd: {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(failover['blocked'][0]['reason'], 'no_backup')
            self.assertEqual(state['claude_model_limit_deferred'], {})

            _notices, lines, _bits = fw.babysit_pass(
                config, state, [dead_first], pr_fetch=lambda _repo: [pr], start_worker=start_worker,
                pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                owner_check=lambda _pr: None, release_worker=lambda _row: 'closed',
                pr_state_fetch=lambda _repo: [pr], now=self.NOW + 90,
            )
            self.assertEqual(len(started), 2, lines)
            fresh_did = started[1][0]
            live_fresh = self._worker(
                did=fresh_did, task_id='task_ver_2', status='running', worker_state='ready',
                title='#7|qa-sdet', agent='claude', model='opus', terminal='term_ver_2',
            )
            fw.babysit_pass(
                config, state, [dead_first, live_fresh], pr_fetch=lambda _repo: [pr], start_worker=start_worker,
                pick=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                owner_check=lambda _pr: None, release_worker=lambda _row: 'closed',
                pr_state_fetch=lambda _repo: [pr], now=self.NOW + 120,
            )
            self.assertEqual(len(started), 2)

    def test_defect_2a_real_usage_gate_never_picks_builder_opus_or_paused_fable(self):
        gate = fw._sibling('usage_gate_family', 'usage-gate.py')
        for builder_model in ('opus', 'claude-opus-5-6'):
            with self.subTest(builder_model=builder_model), tempfile.TemporaryDirectory() as tmp:
                pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
                env = self._seed_usage_gate_env(tmp, pauses, claude_pct=62.0, pause_antigravity=True)
                now = fw.time.time()
                future_iso = fw.datetime.datetime.fromtimestamp(
                    int(now + 4 * 86400), tz=fw.datetime.timezone.utc
                ).strftime('%Y-%m-%dT%H:%M:%SZ')
                screen = self._orca_screen("You've hit your Fable limit · resets %s" % future_iso)
                did = 'ctx_2a_' + builder_model.replace('-', '_').replace('.', '_')
                worker = self._worker(
                    did=did, task_id='task_' + did, title='#7|qa-sdet',
                    agent='claude', model='claude-fable-5-2-high',
                )
                state = {
                    'own_dispatches': {
                        did: {
                            'kind': 'verifier', 'repo': REPO, 'pr': 7, 'head': HEAD,
                            'avoid_family': 'claude', 'builder_agent': 'claude', 'builder_model': builder_model,
                        },
                    },
                }
                starts = []
                with unittest.mock.patch.dict(os.environ, env, clear=False):
                    os.environ.pop('USAGE_GATE_CLI', None)
                    summary = fw.claude_model_limit_watch(
                        self._config(), [worker], state=state, now=now,
                        read=lambda _t, _e: screen,
                        rpc_call=lambda *_a: {'ok': True},
                        run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_2a_backup'},
                        pauses_path=pauses,
                    )
                if starts:
                    self.assertEqual(len(starts), 1)
                    cmd = starts[0]
                    started_agent = cmd[cmd.index('--agent') + 1]
                    started_model = cmd[cmd.index('--model') + 1]
                    if started_agent == 'claude':
                        self.assertNotEqual(gate.claude_model(started_model), 'opus', started_model)
                        self.assertNotEqual(gate.claude_model(started_model), 'fable', started_model)
                    new_row = state['own_dispatches']['ctx_2a_backup']
                    self.assertEqual(new_row['builder_agent'], 'claude')
                    self.assertEqual(new_row['builder_model'], builder_model)
                else:
                    self.assertEqual(summary['restarted'], [])
                    self.assertEqual(fw.dead_verifier(state, [worker], REPO, 7, HEAD), (did, worker))

    def test_defect_2b_same_family_fallback_sonnet_starts_and_carries_builder(self):
        with tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
            did = 'ctx_2b_fable'
            worker = self._worker(did=did, task_id='task_2b', title='#7|qa-sdet', agent='claude', model='claude-fable-5-2-high')
            state = {
                'own_dispatches': {
                    did: {
                        'kind': 'verifier', 'repo': REPO, 'pr': 7, 'head': HEAD,
                        'avoid_family': 'claude', 'builder_agent': 'claude', 'builder_model': 'opus',
                    },
                },
            }
            picker_data = {
                'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True, 'verdict': 'allowed'},
                'candidates': [
                    {'provider': 'claude', 'model': 'opus', 'eligible': False, 'same_family_fallback': True, 'verdict': 'allowed'},
                    {'provider': 'claude', 'model': 'sonnet', 'eligible': False, 'same_family_fallback': True, 'verdict': 'allowed'},
                ],
            }
            starts = []
            summary = fw.claude_model_limit_watch(
                self._config(), [worker], state=state, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=lambda _r, **_kw: picker_data,
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_2b_sonnet'},
                pauses_path=pauses,
            )
            self.assertEqual(len(summary['restarted']), 1)
            self.assertEqual(len(starts), 1)
            cmd = starts[0]
            self.assertEqual(cmd[cmd.index('--agent') + 1], 'claude')
            self.assertEqual(cmd[cmd.index('--model') + 1], 'sonnet')
            new_row = state['own_dispatches']['ctx_2b_sonnet']
            self.assertEqual(new_row['builder_agent'], 'claude')
            self.assertEqual(new_row['builder_model'], 'opus')
            self.assertEqual(new_row['avoid_family'], 'claude')

            fw._record_stall_restart(state, 'ctx_2b_sonnet', {'dispatchId': 'ctx_2b_stall'}, self.NOW + 60, [], {})
            stall_row = state['own_dispatches']['ctx_2b_stall']
            self.assertEqual(stall_row['builder_agent'], 'claude')
            self.assertEqual(stall_row['builder_model'], 'opus')
            self.assertEqual(stall_row['avoid_family'], 'claude')

    def test_defect_2c_verifier_without_builder_or_avoid_family_gives_up_without_starting(self):
        screen = self._orca_screen("You've hit your Fable limit · resets Jan 4, 2027 at 3am (Asia/Taipei)")
        with self.subTest(case='no-builder-no-avoid-family'), tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            did = 'ctx_2c_unknown'
            worker = self._worker(did=did, task_id='task_2c', title='#7|qa-sdet', agent='claude', model='claude-fable-5-2-high')
            state = {'own_dispatches': {did: {'kind': 'verifier', 'repo': REPO, 'pr': 7, 'head': HEAD}}}
            starts = []
            summary = fw.claude_model_limit_watch(
                self._config(), [worker], state=state, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(starts, [])
            self.assertEqual(summary['restarted'], [])
            self.assertEqual(state['claude_model_limit_deferred'], {})
            self.assertEqual(fw.dead_verifier(state, [worker], REPO, 7, HEAD), (did, worker))
            self.assertEqual(len(summary['notices']), 1)
            self.assertIn('%s#7' % REPO, summary['notices'][0])
            self.assertIn('builder is unknown', summary['notices'][0].lower())
            self.assertIn('normal verifier replacement', summary['notices'][0])

        with self.subTest(case='avoid-family-same-as-pick'), tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            did = 'ctx_2c_same_fam'
            worker = self._worker(did=did, task_id='task_2c2', title='#7|qa-sdet', agent='claude', model='claude-fable-5-2-high')
            state = {'own_dispatches': {did: {'kind': 'verifier', 'repo': REPO, 'pr': 7, 'head': HEAD, 'avoid_family': 'claude'}}}
            starts = []
            summary = fw.claude_model_limit_watch(
                self._config(), [worker], state=state, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': False, 'same_family_fallback': True, 'verdict': 'allowed'}},
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_never'},
                pauses_path=pauses,
            )
            self.assertEqual(starts, [])
            self.assertEqual(fw.dead_verifier(state, [worker], REPO, 7, HEAD), (did, worker))
            self.assertIn('builder is unknown', summary['notices'][0].lower())

        with self.subTest(case='avoid-family-different-from-pick'), tempfile.TemporaryDirectory() as tmp:
            pauses = Path(tmp) / 'usage-gate-runtime-pauses.json'
            did = 'ctx_2c_other_fam'
            worker = self._worker(did=did, task_id='task_2c3', title='#7|qa-sdet', agent='claude', model='claude-fable-5-2-high')
            state = {'own_dispatches': {did: {'kind': 'verifier', 'repo': REPO, 'pr': 7, 'head': HEAD, 'avoid_family': 'gemini'}}}
            starts = []
            summary = fw.claude_model_limit_watch(
                self._config(), [worker], state=state, now=self.NOW,
                read=lambda _t, _e: screen,
                rpc_call=lambda *_a: {'ok': True},
                pick=lambda _r, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                run_restart=lambda cmd: starts.append(cmd) or {'dispatchId': 'ctx_2c_ok'},
                pauses_path=pauses,
            )
            self.assertEqual(len(starts), 1)
            self.assertEqual(len(summary['restarted']), 1)


class CiChurnInfraOnlyRetryAndActionsDedup(unittest.TestCase):
    """#3372: stop blind Checks: FAIL retries, skip superseded workflow_notices runs, and dedup active Actions head-checks."""

    APP_REPO = 'owner/app'
    NOW = 1_700_000_000.0
    OLD_HEAD = '1' * 40
    NEW_HEAD = '2' * 40
    MAIN_SHA = '9' * 40

    @classmethod
    def _iso(cls, ts):
        return fw.time.strftime('%Y-%m-%dT%H:%M:%SZ', fw.time.gmtime(ts))

    def _config(self, root):
        return {
            'work_order': None,
            'pr_watch': {'repos': [self.APP_REPO], 'workflows': ['Checks', 'Review']},
            'issue_scan': {
                'enabled': True,
                'repos': [self.APP_REPO],
                'pr_repos': [self.APP_REPO],
                'run': 'run_3372',
                'from_terminal': 'term_coord',
                'host': 'local',
                'agent': 'antigravity',
                'model': 'gemini-helium-high',
                'rework_agent': 'antigravity',
                'rework_model': 'gemini-helium-high',
                'repo_roots': {self.APP_REPO: root},
            },
            'host_caps': {'local': 4},
            'worker_stall': {'needs_elon_label': 'needs-elon', 'needs_redesign_label': 'needs-redesign'},
        }

    def _pr(self, number=42, head=None, comments=(), rollup=(), files=None):
        head = head or self.NEW_HEAD
        return {
            'number': number,
            'state': 'OPEN',
            'isDraft': False,
            'headRefOid': head,
            'headRefName': 'mingster/issue-%d' % number,
            'mergeable': 'MERGEABLE',
            'labels': [],
            'comments': list(comments),
            'statusCheckRollup': list(rollup),
            'files': files if files is not None else [{'path': 'web/src/app.tsx', 'additions': 5, 'deletions': 1}],
            'body': '## Verification\n$ bun test\nexit 0\nBuilder: agent=antigravity model=gemini-helium-high',
        }

    def _failed_run(self, run_id=101, head=None, workflow='Checks', attempt=1, age=60):
        return {
            'databaseId': run_id,
            'workflowName': workflow,
            'attempt': attempt,
            'headSha': head or self.NEW_HEAD,
            'url': 'https://github.com/%s/actions/runs/%d' % (self.APP_REPO, run_id),
            'createdAt': self._iso(self.NOW - age),
        }

    def _scan(self, pr_row, state, root, now=None, actions_runs_fetch=None):
        now = self.NOW if now is None else now
        workers_started = []
        detached_started = []
        if 'issue_scan_backlog_sweep_at' not in state:
            state['issue_scan_backlog_sweep_at'] = now + 300
        notices, log_bits = fw.issue_scan_pass(
            self._config(root),
            state,
            now,
            [],
            list_issues=lambda _r: [],
            list_claimed=lambda _r: [],
            list_backlog=lambda _r: [],
            list_blocked=lambda _r: [],
            list_needs_triage=lambda _r: [],
            list_open=lambda _r: [],
            pr_fetch=lambda _r: [pr_row],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: (workers_started.append(cmd), 0)[1],
            start_detached=lambda cmd, **_kw: (detached_started.append(cmd), 0)[1],
            checks_lock_live=lambda _r: False,
            actions_runs_fetch=actions_runs_fetch,
        )
        return workers_started, detached_started, notices, log_bits

    def test_checks_fail_never_auto_retries_and_routes_directly_to_rework(self):
        fail_comment = {
            'body': 'Checks: FAIL head=%s main=%s\n\nweb/src/app.tsx:10: error TS2322' % (self.NEW_HEAD, self.MAIN_SHA),
            'createdAt': self._iso(self.NOW - 30),
        }
        pr_row = self._pr(comments=[fail_comment])

        # head_checks_duplicate_suppressed suppresses same-head Checks: FAIL even after prior dispatch.
        state_dup = {'head_checks_dispatched': {self.APP_REPO: {'42': {'head': self.NEW_HEAD, 'at': self.NOW - 120, 'stale_main_key': ''}}}}
        self.assertEqual(
            fw.head_checks_duplicate_suppressed(state_dup, self.APP_REPO, pr_row, self.NOW),
            (True, 'checks_fail_exists'),
        )
        self.assertTrue(fw._head_checks_dispatch_in_flight(state_dup, self.APP_REPO, pr_row, self.NOW))

        # issue_scan_pass does not launch head-checks.sh and routes straight to rework.
        with tempfile.TemporaryDirectory() as td:
            workers, detached, _notices, log_bits = self._scan(pr_row, {}, td)
        self.assertEqual(detached, [], log_bits)
        self.assertEqual(len(workers), 1, log_bits)
        self.assertIn('rework', ' '.join(workers[0]).lower())

        # workflow_notices skips blind gh run rerun when PR has Checks: FAIL at current head.
        commands = []
        wf_state = {}
        fw.workflow_notices(
            self._config('/tmp/app'),
            wf_state,
            self.NOW,
            fetch=lambda _r: [self._failed_run(run_id=201, head=self.NEW_HEAD)],
            act=lambda cmd: (commands.append(cmd), 0)[1],
            pr_fetch=lambda _r: [pr_row],
        )
        self.assertEqual(commands, [])

    def test_checks_infra_still_gets_automatic_retry_once(self):
        infra_comment = {
            'body': 'Checks: INFRA head=%s\nResult: exit 137; retryable infra failure' % self.NEW_HEAD,
            'createdAt': self._iso(self.NOW - 30),
        }
        pr_row = self._pr(comments=[infra_comment])

        # Checks: INFRA landing after dispatch clears already_dispatched so retry runs.
        state_dup = {'head_checks_dispatched': {self.APP_REPO: {'42': {'head': self.NEW_HEAD, 'at': self.NOW - 120, 'stale_main_key': ''}}}}
        self.assertEqual(
            fw.head_checks_duplicate_suppressed(state_dup, self.APP_REPO, pr_row, self.NOW),
            (False, ''),
        )

        # issue_scan_pass retries head-checks.sh on Checks: INFRA without dispatching rework.
        with tempfile.TemporaryDirectory() as td:
            workers, detached, _notices, log_bits = self._scan(pr_row, {}, td)
        self.assertEqual(workers, [], log_bits)
        self.assertEqual(len(detached), 1, log_bits)
        self.assertIn('head_checks_start=' + self.NEW_HEAD[:8], log_bits)

        # workflow_notices still reruns Checks: INFRA once on current head (and never twice).
        commands = []
        wf_state = {}
        for run_id in (301, 302):
            fw.workflow_notices(
                self._config('/tmp/app'),
                wf_state,
                self.NOW,
                fetch=lambda _r, rid=run_id: [self._failed_run(run_id=rid, head=self.NEW_HEAD)],
                act=lambda cmd: (commands.append(cmd), 0)[1],
                pr_fetch=lambda _r: [pr_row],
            )
        self.assertEqual(commands, [['gh', 'run', 'rerun', '301', '--repo', self.APP_REPO, '--failed']])

    def test_workflow_notices_skips_superseded_head_and_processes_current_head(self):
        pr_row = self._pr(head=self.NEW_HEAD, comments=[])
        commands = []
        state = {}
        fw.workflow_notices(
            self._config('/tmp/app'),
            state,
            self.NOW,
            fetch=lambda _r: [
                self._failed_run(run_id=401, head=self.OLD_HEAD),
                self._failed_run(run_id=402, head=self.NEW_HEAD),
            ],
            act=lambda cmd: (commands.append(cmd), 0)[1],
            pr_fetch=lambda _r: [pr_row],
        )
        self.assertEqual(commands, [['gh', 'run', 'rerun', '402', '--repo', self.APP_REPO, '--failed']])
        self.assertNotIn('401', state['workflow_watch'][self.APP_REPO])
        self.assertEqual(state['workflow_watch'][self.APP_REPO]['402'], 'rerun')

        # Superseded-only runs trigger nothing and leave pr_fetch error fail-closed.
        commands_old = []
        fw.workflow_notices(
            self._config('/tmp/app'),
            {},
            self.NOW,
            fetch=lambda _r: [self._failed_run(run_id=403, head=self.OLD_HEAD)],
            act=lambda cmd: (commands_old.append(cmd), 0)[1],
            pr_fetch=lambda _r: [pr_row],
        )
        self.assertEqual(commands_old, [])

        commands_err = []
        fw.workflow_notices(
            self._config('/tmp/app'),
            state,
            self.NOW,
            fetch=lambda _r: [self._failed_run(run_id=404, head=self.NEW_HEAD)],
            act=lambda cmd: (commands_err.append(cmd), 0)[1],
            pr_fetch=lambda _r: None,
        )
        self.assertEqual(commands_err, [])
        self.assertEqual(state['workflow_watch'][self.APP_REPO], {'402': 'rerun'})

    def test_actions_active_head_checks_suppresses_local_duplicate(self):
        # Active statusCheckRollup (queued and in_progress) blocks local head-checks.sh without extra API calls.
        for status in ('QUEUED', 'IN_PROGRESS'):
            with self.subTest(source='rollup', status=status):
                pr_row = self._pr(rollup=[{
                    'name': 'head-checks',
                    'status': status,
                    'conclusion': '',
                    'headSha': self.NEW_HEAD,
                }])
                self.assertEqual(
                    fw.head_checks_duplicate_suppressed({}, self.APP_REPO, pr_row, self.NOW),
                    (True, 'actions_in_flight'),
                )
                with tempfile.TemporaryDirectory() as td:
                    _w, detached, _n, log_bits = self._scan(pr_row, {}, td)
                self.assertEqual(detached, [], log_bits)
                self.assertIn('head_checks_dedup=%s:actions_in_flight' % self.NEW_HEAD[:8], log_bits)

        # Active GitHub Actions workflow run via actions_runs_fetch (queued and in_progress) blocks local launch.
        for status in ('queued', 'in_progress'):
            with self.subTest(source='actions_api', status=status):
                pr_row = self._pr(rollup=[])
                fetched = []

                def fetch_runs(repo, sha, st=status):
                    fetched.append((repo, sha))
                    return [{
                        'databaseId': 501,
                        'workflowName': 'head-checks',
                        'status': st,
                        'conclusion': '',
                        'headSha': self.NEW_HEAD,
                    }]

                with tempfile.TemporaryDirectory() as td:
                    _w, detached, _n, log_bits = self._scan(pr_row, {}, td, actions_runs_fetch=fetch_runs)
                self.assertEqual(fetched, [(self.APP_REPO, self.NEW_HEAD)])
                self.assertEqual(detached, [], log_bits)
                self.assertIn('head_checks_dedup=%s:actions_in_flight' % self.NEW_HEAD[:8], log_bits)

    def test_completed_or_non_matching_actions_runs_do_not_block_fresh_head_checks(self):
        cases = (
            ('completed-head-checks', [], [{'databaseId': 601, 'workflowName': 'head-checks', 'status': 'completed', 'conclusion': 'failure', 'headSha': self.NEW_HEAD}]),
            ('different-sha-in-progress', [], [{'databaseId': 602, 'workflowName': 'head-checks', 'status': 'in_progress', 'conclusion': '', 'headSha': self.OLD_HEAD}]),
            ('review-workflow-in-progress', [], [{'databaseId': 603, 'workflowName': 'Review', 'status': 'in_progress', 'conclusion': '', 'headSha': self.NEW_HEAD}]),
            ('rollup-different-sha', [{'name': 'head-checks', 'status': 'IN_PROGRESS', 'conclusion': '', 'headSha': self.OLD_HEAD}], []),
            ('rollup-completed-failure', [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'FAILURE', 'headSha': self.NEW_HEAD}], []),
        )
        for label, rollup, runs in cases:
            with self.subTest(case=label):
                pr_row = self._pr(rollup=rollup)
                self.assertFalse(fw.actions_head_checks_active(pr_row, actions_runs=runs))
                with tempfile.TemporaryDirectory() as td:
                    _w, detached, _n, log_bits = self._scan(
                        pr_row, {}, td, actions_runs_fetch=lambda _r, _s, rows=runs: rows,
                    )
                self.assertEqual(len(detached), 1, (label, log_bits))
                self.assertIn('head_checks_start=' + self.NEW_HEAD[:8], log_bits)

    def test_workflow_notices_keeps_main_schedule_draft_and_local_pass_github_failures(self):
        # 1. Non-PR runs (main push and scheduled runs) still get their 1x rerun.
        main_run = dict(self._failed_run(run_id=701, head=self.MAIN_SHA), headBranch='main', event='push')
        sched_run = dict(self._failed_run(run_id=702, head='3' * 40), headBranch='release', event='schedule')
        pr_old_run = dict(self._failed_run(run_id=703, head=self.OLD_HEAD), headBranch='mingster/issue-42', event='pull_request')
        commands = []
        fw.workflow_notices(
            self._config('/tmp/app'),
            {},
            self.NOW,
            fetch=lambda _r: [main_run, sched_run, pr_old_run],
            act=lambda cmd: (commands.append(cmd), 0)[1],
            pr_fetch=lambda _r: [self._pr(head=self.NEW_HEAD)],
        )
        self.assertEqual(
            commands,
            [
                ['gh', 'run', 'rerun', '701', '--repo', self.APP_REPO, '--failed'],
                ['gh', 'run', 'rerun', '702', '--repo', self.APP_REPO, '--failed'],
            ],
        )

        # 2. A PR with local Checks: PASS still gets a 1x rerun when a GitHub Actions workflow fails.
        pass_comment = {'body': 'Checks: PASS head=%s main=%s' % (self.NEW_HEAD, self.MAIN_SHA), 'createdAt': self._iso(self.NOW - 60)}
        pr_local_pass = self._pr(head=self.NEW_HEAD, comments=[pass_comment])
        commands_pass = []
        fw.workflow_notices(
            self._config('/tmp/app'),
            {},
            self.NOW,
            fetch=lambda _r: [self._failed_run(run_id=704, head=self.NEW_HEAD)],
            act=lambda cmd: (commands_pass.append(cmd), 0)[1],
            pr_fetch=lambda _r: [pr_local_pass],
        )
        self.assertEqual(commands_pass, [['gh', 'run', 'rerun', '704', '--repo', self.APP_REPO, '--failed']])

        # 3. Draft PR current head keeps its 1x rerun; superseded draft commit is skipped.
        draft_pr = dict(self._pr(head=self.NEW_HEAD), isDraft=True)
        commands_draft = []
        fw.workflow_notices(
            self._config('/tmp/app'),
            {},
            self.NOW,
            fetch=lambda _r: [
                self._failed_run(run_id=705, head=self.OLD_HEAD),
                self._failed_run(run_id=706, head=self.NEW_HEAD),
            ],
            act=lambda cmd: (commands_draft.append(cmd), 0)[1],
            pr_fetch=lambda _r: [draft_pr],
        )
        self.assertEqual(commands_draft, [['gh', 'run', 'rerun', '706', '--repo', self.APP_REPO, '--failed']])


if __name__ == '__main__':
    unittest.main()
