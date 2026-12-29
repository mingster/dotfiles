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


class TriageBatchCooldown(unittest.TestCase):
    """#3217: batch open needs-triage issues per repo into one worker pass with a 30-minute per-issue cooldown."""
    T0 = 1_798_538_400.0  # 2026-12-29T10:00:00Z
    OLD = '2026-12-29T09:00:00Z'
    UPDATED = '2026-12-29T10:03:00Z'

    def _config(self, roots, order=None, cooldown_seconds=None):
        scan = {
            'enabled': True,
            'repos': list(roots),
            'run': 'run_x',
            'from_terminal': 'term_c',
            'host': 'local',
            'agent': 'claude',
            'model': 'sonnet',
            'repo_roots': dict(roots),
            'startup': '/bin/true',
        }
        if cooldown_seconds is not None:
            scan['triage_cooldown_seconds'] = cooldown_seconds
        cfg = {'issue_scan': scan, 'host_caps': {'local': 4}, 'work_order': order}
        return cfg

    def _pick(self, _role, avoid_family=None):
        return {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}}

    def _run_triage(self, roots, backlogs, state, now, workers=(), order=None, cooldown_seconds=None, repos=None,
                    start_result=0):
        starts = []
        picks = []
        listed = []
        cfg = self._config(roots, order=order, cooldown_seconds=cooldown_seconds)
        target_repos = list(repos) if repos is not None else list(roots)

        def pick(role, avoid_family=None):
            picks.append((role, avoid_family))
            return self._pick(role, avoid_family=avoid_family)

        def list_backlog(repo):
            listed.append(repo)
            return backlogs.get(repo)

        def do_start(cmd):
            starts.append(cmd)
            return start_result(cmd) if callable(start_result) else start_result

        with unittest.mock.patch.object(fw, 'rpc', return_value={'repos': []}):
            fw.end_pass_clock()
            bits, used = fw.issue_scan_try_triage(
                cfg, state, now, target_repos, 'local', {'admitted': True, 'occupied': 0}, 0, list(workers),
                start_worker=do_start,
                list_backlog=list_backlog,
                pick_fn=pick,
            )
        return starts, bits, used, picks, listed

    def _spec_text(self, command):
        return Path(command[command.index('--spec') + 1]).read_text(encoding='utf-8')

    def test_batches_multiple_needs_triage_issues_per_repo_into_one_worker(self):
        with tempfile.TemporaryDirectory() as tmp:
            root_a = Path(tmp) / 'repo-a'
            root_b = Path(tmp) / 'repo-b'
            root_a.mkdir()
            root_b.mkdir()
            roots = {'o/repo-a': str(root_a), 'o/repo-b': str(root_b)}
            backlogs = {
                'o/repo-a': {12: self.OLD, 10: self.OLD, 11: self.OLD},
                'o/repo-b': {21: self.OLD, 20: self.OLD},
            }
            state = {}
            starts, bits, used, _picks, _listed = self._run_triage(
                roots, backlogs, state, self.T0, repos=['o/repo-a', 'o/repo-a', 'o/repo-b'],
            )
            self.assertEqual(used, 2, bits)
            self.assertEqual(len(starts), 2, bits)
            self.assertIn('triage_start=3', bits)
            self.assertIn('triage_start=2', bits)
            self.assertIn('triage_skip_live', bits)

            spec_a = self._spec_text(starts[0])
            spec_b = self._spec_text(starts[1])
            self.assertIn('Repository: o/repo-a', spec_a)
            self.assertIn('Batched issues: #10, #11, #12', spec_a)
            self.assertIn('Work ONLY this triage batch for o/repo-a: #10, #11, #12', spec_a)
            self.assertIn('- [ ] Every issue in this triage batch (#10, #11, #12) got one outcome:', spec_a)
            self.assertIn('- Any issue outside this triage batch (#10, #11, #12)', spec_a)
            self.assertNotIn('every open issue labeled', spec_a)
            self.assertNotIn('Every open `needs-triage`', spec_a)
            self.assertIn('Repository: o/repo-b', spec_b)
            self.assertIn('Batched issues: #20, #21', spec_b)

            # Generated batched spec passes brief-lint.sh.
            spec_path = starts[0][starts[0].index('--spec') + 1]
            lint = subprocess.run(
                ['bash', str(ROOT / 'brief-lint.sh'), spec_path, str(ROOT.parent)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(lint.returncode, 0, lint.stdout + lint.stderr)
            self.assertEqual(sorted(state['issue_scan_triage_attempts']['o/repo-a']), ['10', '11', '12'])
            self.assertEqual(sorted(state['issue_scan_triage_attempts']['o/repo-b']), ['20', '21'])

    def test_cooldown_suppresses_unchanged_issues_and_batches_only_new_ones(self):
        with tempfile.TemporaryDirectory() as tmp:
            roots = {REPO: tmp}
            state = {}
            urgent = {'min_active': 3, 'target_workers': 8}
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.OLD, 11: self.OLD}}, state, self.T0, order=urgent,
            )
            self.assertEqual((len(starts), used), (1, 1), bits)

            # 5 minutes later, identical backlog is suppressed without spawning a duplicate worker.
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.OLD, 11: self.OLD}}, state, self.T0 + 300, order=urgent,
            )
            self.assertEqual((starts, used), ([], 0), bits)
            self.assertIn('triage_skip_unchanged', bits)

            # 5 minutes later, #11 closed/promoted so only unchanged #10 remains: still inside 30-min cooldown.
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.OLD}}, state, self.T0 + 600, order=urgent,
            )
            self.assertEqual((starts, used), ([], 0), bits)
            self.assertIn('triage_skip_cooldown', bits)

            # New issue #12 arrives inside #10's cooldown: batch contains only #12 and keeps #10's original attempt time.
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.OLD, 12: self.OLD}}, state, self.T0 + 900, order=urgent,
            )
            self.assertEqual((len(starts), used), (1, 1), bits)
            self.assertIn('triage_start=1', bits)
            spec = self._spec_text(starts[0])
            self.assertIn('Batched issues: #12', spec)
            self.assertNotIn('#10', spec)
            self.assertEqual(state['issue_scan_triage_attempts'][REPO]['10']['at'], self.T0)
            self.assertEqual(state['issue_scan_triage_attempts'][REPO]['12']['at'], self.T0 + 900)

    def test_retriggers_when_updated_at_advances_while_keeping_non_urgent_interval(self):
        with tempfile.TemporaryDirectory() as tmp:
            roots = {REPO: tmp}
            state = {}
            urgent = {'min_active': 3, 'target_workers': 8}
            starts, _bits, _used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.OLD, 11: self.OLD}}, state, self.T0,
            )
            self.assertEqual(len(starts), 1)

            # Non-urgent pass inside the 2-hour interval keeps waiting for already-seen issues even if updatedAt moves.
            starts, bits, _used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.UPDATED, 11: self.OLD}}, state, self.T0 + 300,
            )
            self.assertEqual(starts, [])
            self.assertIn('triage_skip_recent', bits)

            # Under urgent (or after the 2-hour interval), #10's advanced updatedAt skips cooldown and batches only #10.
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.UPDATED, 11: self.OLD}}, state, self.T0 + 360, order=urgent,
            )
            self.assertEqual((len(starts), used), (1, 1), bits)
            self.assertIn('triage_start=1', bits)
            spec = self._spec_text(starts[0])
            self.assertIn('Batched issues: #10', spec)
            self.assertIn('Work ONLY this triage batch for %s: #10' % REPO, spec)
            self.assertNotIn('#11', spec)
            self.assertEqual(state['issue_scan_triage_attempts'][REPO]['10']['updated_at'], self.UPDATED)

            # Next pass with no further change stays suppressed.
            starts, _bits, _used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.UPDATED, 11: self.OLD}}, state, self.T0 + 660, order=urgent,
            )
            self.assertEqual(starts, [])

    def test_worker_own_edit_settles_without_retriggering_and_owner_reply_retriggers(self):
        worker_edit = '2026-12-29T10:02:00Z'
        owner_reply = '2026-12-29T10:12:00Z'
        urgent = {'min_active': 3, 'target_workers': 8}
        with tempfile.TemporaryDirectory() as tmp:
            roots = {REPO: tmp}
            state = {}
            # Pass 1: dispatch ctx_t1 starts on #10 and #11 (marks both pending until dispatch finishes).
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.OLD, 11: self.OLD}}, state, self.T0, order=urgent,
                start_result=fw.BabysitStartResult(0, '', 'ctx_t1'),
            )
            self.assertEqual((len(starts), used), (1, 1), bits)
            self.assertTrue(state['issue_scan_triage_attempts'][REPO]['10']['pending'])

            # Pass 2: ctx_t1 is still live; duplicate start refused.
            live_t1 = {
                'dispatchId': 'ctx_t1', 'dispatchStatus': 'running', 'terminalState': 'active',
                '_task_title': '#0|architect-pm',
                'projection': {'liveness': {'verdict': 'live'}, 'workspace': {'id': 'wt::%s' % tmp}},
            }
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: worker_edit}}, state, self.T0 + 180, workers=[live_t1], order=urgent,
            )
            self.assertEqual((starts, used), ([], 0), bits)
            self.assertIn('triage_skip_live', bits)

            # Pass 3: ctx_t1 finished after commenting on ready-for-human #10 (updatedAt -> worker_edit) and promoting #11.
            # Post-worker updatedAt settles as the new cooldown baseline so no second worker starts.
            done_t1 = dict(live_t1, dispatchStatus='completed', terminalState='released',
                           projection={'liveness': {'verdict': 'exited'}, 'workspace': {'id': 'wt::%s' % tmp}})
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: worker_edit}}, state, self.T0 + 300, workers=[done_t1], order=urgent,
            )
            self.assertEqual((starts, used), ([], 0), bits)
            self.assertEqual(state['issue_scan_triage_attempts'][REPO]['10']['updated_at'], worker_edit)
            self.assertFalse(state['issue_scan_triage_attempts'][REPO]['10']['pending'])
            self.assertNotIn('11', state['issue_scan_triage_attempts'][REPO])

            # Pass 4: #10 remains unchanged on the next pass; stays suppressed.
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: worker_edit}}, state, self.T0 + 600, workers=[done_t1], order=urgent,
            )
            self.assertEqual((starts, used), ([], 0), bits)

            # Pass 5: owner replies to #10 (updatedAt advances past settled worker_edit) -> re-triggers for #10.
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: owner_reply}}, state, self.T0 + 900, workers=[done_t1], order=urgent,
                start_result=fw.BabysitStartResult(0, '', 'ctx_t2'),
            )
            self.assertEqual((len(starts), used), (1, 1), bits)
            self.assertIn('Batched issues: #10', self._spec_text(starts[0]))

    def test_fast_worker_settle_preserves_new_unseen_issue_in_same_pass(self):
        worker_edit = '2026-12-29T10:02:00Z'
        with tempfile.TemporaryDirectory() as tmp:
            roots = {REPO: tmp}
            state = {}
            starts, _bits, _used, _p, _l = self._run_triage(
                roots, {REPO: {10: self.OLD}}, state, self.T0,
                start_result=fw.BabysitStartResult(0, '', 'ctx_fast'),
            )
            self.assertEqual(len(starts), 1)
            # Worker finishes before the next pass after editing #10, and new issue #12 arrives in the meantime.
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: worker_edit, 12: worker_edit}}, state, self.T0 + 300,
                start_result=fw.BabysitStartResult(0, '', 'ctx_next'),
            )
            self.assertEqual((len(starts), used), (1, 1), bits)
            self.assertIn('triage_start=1', bits)
            spec = self._spec_text(starts[0])
            self.assertIn('Batched issues: #12', spec)
            self.assertNotIn('#10', spec)
            self.assertEqual(state['issue_scan_triage_attempts'][REPO]['10']['updated_at'], worker_edit)
            self.assertFalse(state['issue_scan_triage_attempts'][REPO]['10']['pending'])
            self.assertTrue(state['issue_scan_triage_attempts'][REPO]['12']['pending'])

            # While ctx_next is live on #12, an owner replies to cooling #10; settling ctx_next must not swallow #10.
            owner_reply = '2026-12-29T10:12:00Z'
            live_next = {
                'dispatchId': 'ctx_next', 'dispatchStatus': 'running', 'terminalState': 'active',
                '_task_title': '#0|architect-pm',
                'projection': {'liveness': {'verdict': 'live'}, 'workspace': {'id': 'wt::%s' % tmp}},
            }
            urgent = {'min_active': 3, 'target_workers': 8}
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: owner_reply, 12: worker_edit}}, state, self.T0 + 420,
                workers=[live_next], order=urgent,
            )
            self.assertEqual((starts, used), ([], 0), bits)
            self.assertFalse(state['issue_scan_triage_attempts'][REPO]['10']['pending'])

            done_next = dict(live_next, dispatchStatus='completed', terminalState='released',
                             projection={'liveness': {'verdict': 'exited'}, 'workspace': {'id': 'wt::%s' % tmp}})
            starts, bits, used, _p, _l = self._run_triage(
                roots, {REPO: {10: owner_reply, 12: owner_reply}}, state, self.T0 + 600,
                workers=[done_next], order=urgent, start_result=fw.BabysitStartResult(0, '', 'ctx_owner'),
            )
            self.assertEqual((len(starts), used), (1, 1), bits)
            spec = self._spec_text(starts[0])
            self.assertIn('Batched issues: #10', spec)
            self.assertNotIn('#12', spec)

    def test_cooldown_boundary_defaults_to_thirty_minutes(self):
        attempts = {'10': {'at': self.T0, 'updated_at': self.OLD}}
        self.assertEqual(fw.triage_eligible_issues({10: self.OLD}, attempts, self.T0 + 1799), {})
        self.assertEqual(fw.triage_eligible_issues({10: self.OLD}, attempts, self.T0 + 1800), {10: self.OLD})
        self.assertEqual(fw.triage_eligible_issues({10: self.UPDATED}, attempts, self.T0 + 10), {10: self.UPDATED})

    def test_active_triage_worker_refuses_duplicate_spawn_per_repo(self):
        with tempfile.TemporaryDirectory() as tmp:
            root_a = Path(tmp) / 'repo-a'
            root_b = Path(tmp) / 'repo-b'
            root_a.mkdir()
            root_b.mkdir()
            roots = {'o/repo-a': str(root_a), 'o/repo-b': str(root_b)}
            backlogs = {'o/repo-a': {10: self.OLD}, 'o/repo-b': {20: self.OLD}}

            live_a = {
                'dispatchId': 'ctx_a',
                'dispatchStatus': 'running',
                'terminalState': 'active',
                '_task_title': '#0|architect-pm',
                'projection': {
                    'liveness': {'verdict': 'live'},
                    'workspace': {'id': 'wt::%s' % root_a},
                },
            }
            starts, bits, used, _picks, listed = self._run_triage(
                roots, backlogs, {}, self.T0, workers=[live_a],
            )
            self.assertEqual((len(starts), used), (1, 1), bits)
            self.assertIn('triage_skip_live', bits)
            self.assertEqual(listed, ['o/repo-b'])
            self.assertIn('Repository: o/repo-b', self._spec_text(starts[0]))

            # Live triage worker with no repo info fails safe and refuses spawning for any repo.
            live_unknown = {
                'dispatchId': 'ctx_u',
                'dispatchStatus': 'running',
                'terminalState': 'active',
                '_task_title': '#0|architect-pm',
                'projection': {'liveness': {'verdict': 'live'}},
            }
            starts, bits, used, picks, listed = self._run_triage(
                roots, backlogs, {}, self.T0, workers=[live_unknown],
            )
            self.assertEqual((starts, used, picks, listed), ([], 0, [], []), bits)
            self.assertEqual(bits.count('triage_skip_live'), 2)

            # Settled/exited triage worker does not block a fresh triage pass.
            exited_a = dict(live_a, dispatchStatus='completed', terminalState='released',
                            projection={'liveness': {'verdict': 'exited'}, 'workspace': {'id': 'wt::%s' % root_a}})
            starts, bits, used, _picks, _listed = self._run_triage(
                {'o/repo-a': str(root_a)}, {'o/repo-a': {10: self.OLD}}, {}, self.T0, workers=[exited_a],
            )
            self.assertEqual((len(starts), used), (1, 1), bits)

    def test_corrupt_or_missing_cooldown_entries_fail_safe_without_crashing(self):
        with tempfile.TemporaryDirectory() as tmp:
            roots = {REPO: tmp}
            backlog = {10: self.OLD, 11: self.OLD, 12: self.OLD, 13: self.OLD}
            corrupt_states = [
                {'issue_scan_triage_attempts': 'not-a-dict', 'issue_scan_triage_at': [], 'issue_scan_triage_seen': 42},
                {'issue_scan_triage_attempts': {REPO: 'corrupt'}},
                {'issue_scan_triage_attempts': {REPO: {
                    '10': 'bad-entry',
                    '11': {'at': 'not-a-float', 'updated_at': self.OLD},
                    '12': {'at': True, 'updated_at': self.OLD},
                    '13': {'at': self.T0 - 60, 'updated_at': 'not-a-timestamp'},
                }}},
            ]
            for idx, state in enumerate(corrupt_states):
                with self.subTest(case=idx):
                    starts, bits, used, _p, _l = self._run_triage(
                        roots, {REPO: backlog}, state, self.T0, cooldown_seconds='bad-cooldown',
                    )
                    self.assertEqual((len(starts), used), (1, 1), bits)
                    self.assertIn('triage_start=4', bits)
                    self.assertEqual(sorted(state['issue_scan_triage_attempts'][REPO]), ['10', '11', '12', '13'])


if __name__ == '__main__':
    unittest.main()
