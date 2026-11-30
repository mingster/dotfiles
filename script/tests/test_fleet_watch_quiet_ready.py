"""#2137: a `ready` worker left on an empty prompt gets its brief once more, then is released."""
import copy
import importlib.util
import unittest
from pathlib import Path
from unittest.mock import patch
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_quiet_ready', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

NOW = 1_796_000_000  # a real epoch, so millisecond output times read as milliseconds
CONFIG = {'runs': [{'id': 'run_1', 'terminal': 'term_coord'}]}
RULE = '─' * 60

# Captured from a fresh idle Claude Code terminal (2026-11-30), path and status names scrubbed.
IDLE = '\n'.join([
    ' ▐▛███▛█   Claude Code v2.1.332',
    '▝▜██████▀  Opus 5.5 with medium effort',
    ' ▝▝   ▝▝   ~/work/repo',
    '            Advisor Tool (experimental) is on and may use more tokens · /advisor',
    RULE,
    '❯ Try "how does .zshrc work?"',
    RULE,
    '  [Opus 5.5] ~/work/repo | ctx: 0%',
    '  ⏵⏵ bypass permissions on (shift+tab to cycle)',
])
IDLE_BARE = IDLE.replace('❯ Try "how does .zshrc work?"', '❯')
# Captured from a busy Claude Code worker: the input box is empty while the agent works.
BUSY = '\n'.join([
    '⏺ Reading the issue.',
    '  Ran 7 shell commands',
    '● Creating… (1m 24s · ↓ 6.1k tokens)',
    RULE, '❯', RULE,
    '  [Opus 5.5] ~/work/repo | ctx: 11%',
    '  ⏵⏵ bypass permissions on (shift+tab to cycle) · esc to interrupt',
])
TOOL = '\n'.join(['⏺ Bash(bash script/checks-local.sh)', '  ⎿  Running…', RULE, '❯', RULE,
                  '  ⏵⏵ bypass permissions on (shift+tab to cycle)'])
AGENT_TEXT = '\n'.join(['⏺ Opened PR 12. Waiting on checks.', RULE, '❯', RULE,
                        '  ⏵⏵ bypass permissions on (shift+tab to cycle)'])
ECHO = '\n'.join([RULE, '❯ You are working inside Orca, a multi-agent IDE.', '  You are a dispatched worker.', RULE,
                  '  ⏵⏵ bypass permissions on (shift+tab to cycle)'])
SHELL = '░▒▓ ~/work/repo $ 02:38\n❯                                   host '


def ms(seconds):
    return int(seconds * 1000)


class Clock:
    def __init__(self, t):
        self.t = t

    def __call__(self):
        return self.t


class Fleet:
    """Fake orca for one worker terminal: screen text, lastOutputAt (ms), briefs. Records every call."""

    def __init__(self, clock, screen=IDLE, out=NOW - 30):
        self.clock = clock
        self.screen = screen
        self.out = ms(out) if out is not None else None
        self.calls = []
        self.read_fails = False
        self.on_send = None

    def __call__(self, *args):
        self.calls.append(args)
        verb = tuple(args[:2])
        if verb == ('orchestration', 'dispatch-show'):
            return {'preamble': 'You are working inside Orca, a multi-agent IDE.\nBRIEF'}
        if verb == ('terminal', 'read'):
            if self.read_fails:
                raise fw.OrcaReadError('read failed')
            return {'terminal': {'tail': self.screen.split('\n')}}
        if verb == ('terminal', 'show'):
            return {'terminal': {'handle': args[args.index('--terminal') + 1], 'lastOutputAt': self.out}}
        if verb == ('terminal', 'send') and self.on_send:
            self.on_send()
        return {}

    def sends(self):
        return [c for c in self.calls if c[:2] == ('terminal', 'send')]


def row(did='ctx_q', state='ready', **extra):
    r = {'dispatchId': did, 'taskId': 'task_' + did, 'state': state, 'terminal': 'term_q', 'terminalState': 'active',
         'dispatchStatus': 'dispatched', 'projection': {'outcome': 'in_progress'}, 'agent': 'claude',
         '_task_title': '#77|fullstack-dev'}
    fw._set_row_host(r, {})
    r.update({'_repo': 'o/r', **extra})
    return r


class Base(unittest.TestCase):
    def setUp(self):
        fw._PROTECTED_HANDLES.clear()
        fw._LIVE_TERMINALS.clear()
        self.addCleanup(fw._PROTECTED_HANDLES.clear)
        self.addCleanup(fw._LIVE_TERMINALS.clear)
        self.clock = Clock(NOW)
        self.fleet = Fleet(self.clock)
        self.state = {}
        self.released = []
        self.edits = []
        self.release_result = 'closed'

    def reap(self, t, rows=None, messages=None):
        """One pass at pass time `t`; the wall clock starts at `t` and only a slow send moves it on."""
        if self.clock.t < t:
            self.clock.t = t

        def release(r):
            self.released.append(r['dispatchId'])
            return self.release_result

        with patch.object(fw.time, 'time', self.clock):
            return fw.quiet_ready_reaper(CONFIG, self.state, t, [row()] if rows is None else rows, self.fleet,
                                         release, act=lambda argv: self.edits.append(argv) or 0, messages=messages)


class EmptyPrompt(unittest.TestCase):
    def test_idle_claude_screens_are_empty_prompts(self):
        self.assertTrue(fw.screen_is_empty_prompt(IDLE, 'claude'))
        self.assertTrue(fw.screen_is_empty_prompt(IDLE_BARE, 'claude'))

    def test_work_brief_shell_and_unknown_agents_are_not(self):
        for text in (BUSY, TOOL, AGENT_TEXT, ECHO, SHELL, ''):
            self.assertFalse(fw.screen_is_empty_prompt(text, 'claude'), text)
        for agent in ('antigravity', 'grok', 'codex', ''):
            self.assertFalse(fw.screen_is_empty_prompt(IDLE, agent))


class QuietReadyReaper(Base):
    def test_resend_at_5_minutes_then_release_15_minutes_after_the_send(self):
        for t in (NOW, NOW + 299):
            self.assertEqual(self.reap(t), [])
        self.assertEqual(self.fleet.sends(), [])
        self.assertEqual(self.reap(NOW + 300), [])
        self.assertEqual(len(self.fleet.sends()), 1)
        self.assertIn('term_q', self.fleet.sends()[0])
        self.assertEqual(self.reap(NOW + 1199), [])
        self.assertEqual(self.released, [])
        notices = self.reap(NOW + 1200)
        self.assertEqual(self.released, ['ctx_q'])
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertIn('quiet_ready ctx_q not started 15 minutes after a resent brief: released', notices[0])
        self.assertIn('o/r#77 back to ready-for-agent', notices[0])
        self.assertEqual(self.edits, [['gh', 'issue', 'edit', '77', '--repo', 'o/r', '--add-label', 'ready-for-agent',
                                       '--remove-label', fw.ISSUE_CLAIM_LABEL]])
        self.assertEqual(self.reap(NOW + 3000), [])
        self.assertEqual((self.released, len(self.fleet.sends())), (['ctx_q'], 1))

    def test_a_slow_send_stamps_resent_at_from_the_real_send_time(self):
        # The send returns 90 s after the pass `now` and its echo moves lastOutputAt to the real send time.
        sent_at = NOW + 300 + 90

        def slow_send():
            self.clock.t = sent_at
            self.fleet.out = ms(sent_at)
            self.fleet.screen = ECHO
        self.fleet.on_send = slow_send
        self.reap(NOW)
        self.reap(NOW + 300)
        self.assertEqual(len(self.fleet.sends()), 1)
        self.assertEqual(self.state['quiet_ready']['ctx_q']['resent_at'], sent_at)
        self.reap(NOW + 600)  # the echo is on screen, its output time is the send time: not started
        self.assertIn('ctx_q', self.state['quiet_ready'])
        self.fleet.screen = IDLE  # the brief was lost again
        self.reap(NOW + 900)
        self.reap(sent_at + 899)
        self.assertEqual(self.released, [])
        notices = self.reap(sent_at + 900)
        self.assertEqual(self.released, ['ctx_q'])
        self.assertIn('15 minutes after a resent brief', notices[0])

    def test_a_resent_brief_left_on_screen_with_no_newer_output_is_released(self):
        sent_at = NOW + 300

        def echo_only():
            self.fleet.out = ms(sent_at)
            self.fleet.screen = ECHO
        self.fleet.on_send = echo_only
        self.reap(NOW)
        self.reap(NOW + 300)
        self.reap(sent_at + 899)
        self.assertEqual(self.released, [])
        notices = self.reap(sent_at + 900)
        self.assertEqual(self.released, ['ctx_q'])
        self.assertEqual(len(notices), 1)

    def test_output_after_the_resend_with_a_busy_screen_means_started(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        self.fleet.out, self.fleet.screen = ms(NOW + 400), BUSY
        self.reap(NOW + 400)
        self.assertNotIn('ctx_q', self.state['quiet_ready'])
        self.reap(NOW + 2000)
        self.assertEqual((self.released, len(self.fleet.sends())), ([], 1))

    def test_output_after_the_resend_on_a_still_empty_prompt_is_ignored(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        self.fleet.out = ms(NOW + 600)
        self.reap(NOW + 600)
        self.assertEqual(self.released, [])
        self.reap(NOW + 1200)
        self.assertEqual(self.released, ['ctx_q'])

    def test_output_before_the_resend_restarts_the_clock_and_keeps_the_watch(self):
        self.reap(NOW)
        self.fleet.out = ms(NOW + 200)  # SessionStart hooks still printing
        self.reap(NOW + 200)
        self.assertIn('ctx_q', self.state['quiet_ready'])
        self.reap(NOW + 300)
        self.reap(NOW + 499)
        self.assertEqual(self.fleet.sends(), [])
        self.reap(NOW + 500)
        self.assertEqual(len(self.fleet.sends()), 1)

    def test_a_working_screen_is_never_resent_or_released(self):
        for screen in (BUSY, TOOL, AGENT_TEXT):
            with self.subTest(screen=screen.split('\n')[0]):
                self.setUp()
                self.reap(NOW)  # first seen on an empty prompt
                self.assertIn('ctx_q', self.state['quiet_ready'])
                self.fleet.screen = screen
                for t in (NOW + 100, NOW + 300, NOW + 1200, NOW + 5000):
                    self.assertEqual(self.reap(t), [])
                    self.assertEqual(self.state['quiet_ready'], {})
                self.assertEqual((self.fleet.sends(), self.released), ([], []))

    def test_a_gap_pass_keeps_the_entry_and_its_timers(self):
        self.reap(NOW)
        entry = copy.deepcopy(self.state['quiet_ready']['ctx_q'])
        self.fleet.out = None
        self.reap(NOW + 100)
        self.fleet.out = ms(NOW - 30)
        self.reap(NOW + 150, rows=[row(_host_read=False)])
        self.fleet.read_fails = True
        self.reap(NOW + 200)
        self.assertEqual(self.state['quiet_ready']['ctx_q'], entry)
        self.fleet.read_fails = False
        self.reap(NOW + 300)
        self.assertEqual(len(self.fleet.sends()), 1)

    def test_a_gap_after_the_resend_keeps_the_release_on_time(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        self.fleet.out = None
        self.reap(NOW + 900)
        self.fleet.out = ms(NOW - 30)
        self.reap(NOW + 1200)
        self.assertEqual(self.released, ['ctx_q'])

    def test_mail_from_the_dispatch_stops_the_watch(self):
        mails = (
            {'id': 'm1', 'type': 'ask', 'from': 'term_q', 'to': 'peer:x', 'subject': 'q'},
            {'id': 'm2', 'type': 'status', 'from': 'term_other', 'payload': {'dispatchId': 'ctx_q'}},
        )
        for mail in mails:
            with self.subTest(mail=mail['id']):
                self.setUp()
                self.reap(NOW)
                self.assertIn('ctx_q', self.state['quiet_ready'])
                self.reap(NOW + 300, messages=[mail])
                self.assertEqual(self.state['quiet_ready'], {})
                self.assertEqual(self.fleet.sends(), [])

    def test_mail_to_the_worker_is_not_a_start(self):
        self.reap(NOW)
        self.reap(NOW + 300, messages=[{'id': 'm1', 'type': 'status', 'from': 'peer:x', 'to': 'dispatch:ctx_q'}])
        self.assertEqual(len(self.fleet.sends()), 1)

    def test_a_dispatch_gone_from_the_inventory_leaves_the_book(self):
        self.reap(NOW)
        self.reap(NOW + 100, rows=[])
        self.assertEqual(self.state['quiet_ready'], {})

    def test_a_failed_release_is_retried_next_pass(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        self.release_result = 'kept:live'
        self.assertEqual(self.reap(NOW + 1200), [])
        self.assertFalse(self.state['quiet_ready']['ctx_q'].get('reaped'))
        self.release_result = 'kept:no_handle'
        self.assertEqual(len(self.reap(NOW + 1300)), 1)
        self.assertEqual(self.released, ['ctx_q', 'ctx_q'])

    def test_rows_that_are_not_live_ready_rows_are_left_alone(self):
        for r in (row(state='start_unknown'), row(terminalState='exited'), row(dispatchId=None)):
            self.reap(NOW, rows=[r])
            self.reap(NOW + 2000, rows=[r])
        self.assertEqual((self.fleet.sends(), self.released), ([], []))


class Wiring(Base):
    def test_reaper_owned_covers_both_books(self):
        self.state['start_unknown'] = {'ctx_u': {'at': NOW}}
        self.reap(NOW)
        self.assertEqual(fw.reaper_owned(self.state), {'ctx_u', 'ctx_q'})

    def test_stall_pass_takes_no_action_on_a_quiet_ready_dispatch(self):
        from test_fleet_watch_stall import T0, WINDOW, base_worker, mark_own, stall_test_config
        own = base_worker(dispatchId='disp_own', agentTerminalHandle='term_own')
        quiet = {'term_own': int((T0 - 4 * WINDOW) * 1000)}

        def run(book):
            calls = []
            state = mark_own({'quiet_ready': book}, 'disp_own')
            notices, _ = fw.worker_stall_pass(
                stall_test_config(), state, T0, [copy.deepcopy(own)], quiet,
                lambda *a: calls.append(a) or {}, act=lambda _argv: 0, head_of=lambda _w: 'sha1',
                holds_work=lambda _w: False, pr_list=lambda _repo: [], reaper=fw.reaper_owned(state))
            return notices, [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]

        notices, stops = run({})
        self.assertEqual(len(stops), 1)
        self.assertEqual(run({'disp_own': {'at': T0}}), ([], []))

    def test_run_phase_catch_logs_and_returns_skipped(self):
        def boom():
            raise RuntimeError('bad row')
        lines = []
        with patch.object(fw, 'log_fleet_watch', lines.append):
            self.assertEqual(fw.run_phase('quiet_ready', boom, ['skipped'], catch=True), ['skipped'])
        self.assertEqual(lines, ["phase quiet_ready failed: RuntimeError('bad row')"])
        with self.assertRaises(RuntimeError):
            fw.run_phase('other', boom, [])

    def test_main_runs_quiet_ready_after_reap_with_catch_and_saves_state_after(self):
        source = (Path(__file__).parent.parent / 'fleet-watch.py').read_text()
        body = source[source.index('\ndef _main('):]
        reap = body.index("run_phase('reap'")
        quiet = body.index("run_phase('quiet_ready'")
        call = body[quiet:body.index('\n', quiet)]
        self.assertLess(reap, quiet)
        self.assertIn('catch=True', call)
        self.assertIn("messages=inv['messages']", call)
        self.assertLess(quiet, body.rindex('save_state(args.state, state)'))
        self.assertLess(body.rindex('if inventory_ok:', 0, quiet), quiet)
        self.assertGreater(body.index("run_phase('sweep'"), quiet)


if __name__ == '__main__':
    unittest.main()
