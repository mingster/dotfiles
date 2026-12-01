"""#2137: a `ready` worker whose screen shows no turn gets its brief once more, then is released."""
import re
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)
from fleet_watch_test_env import isolated_main_env

spec = importlib.util.spec_from_file_location('fleet_watch_quiet_ready', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

NOW = 1_796_000_000
CONFIG = {'runs': [{'id': 'run_1', 'terminal': 'term_coord'}]}
FIXTURES = Path(__file__).parent / 'fixtures' / 'fleet-watch' / 'quiet_ready'


def fixture(name):
    return (FIXTURES / (name + '.txt')).read_text()


IDLE = fixture('fresh_idle')
PASTED = fixture('pasted_unsent')
TOOL = fixture('tool_running')
SPINNER = fixture('spinner_no_tool')
FINISHED = fixture('turn_finished')
NOTICE = fixture('notice_and_preamble')
# The lost brief: Orca's preamble typed above the box, never run (built from the real idle screen).
LOST = NOTICE


class Clock:
    def __init__(self, t):
        self.t = t

    def __call__(self):
        return self.t


class Fleet:
    """Fake orca for one worker terminal: a screen and the briefs sent. Records every call."""

    def __init__(self):
        self.screen = IDLE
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
        self.fleet = Fleet()
        self.state = {}
        self.released = []
        self.edits = []
        self.release_result = 'closed'

    def reap(self, t, rows=None, messages=None, holds_ok=True):
        """One pass at pass time `t`; the wall clock starts at `t` and only a slow send moves it on."""
        if self.clock.t < t:
            self.clock.t = t

        def release(r):
            self.released.append(r['dispatchId'])
            return self.release_result

        with patch.object(fw.time, 'time', self.clock):
            return fw.quiet_ready_reaper(CONFIG, self.state, t, [row()] if rows is None else rows, self.fleet,
                                         release, act=lambda argv: self.edits.append(argv) or 0, messages=messages,
                                         holds_ok=holds_ok)

    def entry(self):
        return self.state['quiet_ready']['ctx_q']


class ScreenClass(unittest.TestCase):
    def test_every_fixture_has_its_class(self):
        for name, text, want in (('fresh_idle', IDLE, 'idle'), ('pasted_unsent', PASTED, 'idle'),
                                 ('tool_running', TOOL, 'active'), ('spinner_no_tool', SPINNER, 'active'),
                                 ('turn_finished', FINISHED, 'active'), ('notice_and_preamble', NOTICE, 'idle')):
            self.assertEqual(fw.screen_class(text, 'claude'), want, name)

    def test_any_other_agent_or_a_non_string_is_unknown(self):
        for agent in ('antigravity', 'grok', 'codex', ''):
            self.assertEqual(fw.screen_class(IDLE, agent), 'unknown')
        for text in (None, b'x', 7):
            self.assertEqual(fw.screen_class(text, 'claude'), 'unknown')

    def test_a_plain_shell_or_empty_screen_is_unknown(self):
        self.assertEqual(fw.screen_class('░▒▓ ~/work/repo $ 02:38\n❯ ls', 'claude'), 'unknown')
        self.assertEqual(fw.screen_class('', 'claude'), 'unknown')

    def test_hook_result_lines_alone_are_not_active(self):
        text = IDLE.replace('──', '  ⎿  SessionStart hook ran\n──', 1)
        self.assertEqual(fw.screen_class(text, 'claude'), 'idle')

    def test_a_finished_turn_summary_alone_is_active(self):
        # The agent text line scrolled off the top of a long reply; only the summary and the input box remain.
        tail = FINISHED.split('✻ Churned', 1)[1]
        text = '  continuation of a long reply\n✻ Churned' + tail
        self.assertNotIn('⏺', text)
        self.assertEqual(fw.screen_class(text, 'claude'), 'active')

    def test_a_pasted_placeholder_in_the_box_is_idle(self):
        # Constructed from fresh_idle: the box holds Claude Code's paste placeholder, nothing was sent.
        text = re.sub(r'(?m)^❯.*$', '❯ [Pasted text #1 +40 lines]', IDLE, count=1)
        self.assertIn('[Pasted text', text)
        self.assertEqual(fw.screen_class(text, 'claude'), 'idle')

    def test_each_activity_sign_is_active(self):
        for line in ('⏺ Reading the issue.', '● Creating… (1m 24s)', '✻ Brewing… (3s)', 'x · esc to interrupt'):
            self.assertEqual(fw.screen_class(line + '\n' + IDLE, 'claude'), 'active', line)


class QuietReadyReaper(Base):
    def test_lost_brief_resent_at_5_minutes_and_released_15_minutes_after_the_real_send(self):
        self.fleet.screen = LOST
        sent_at = NOW + 300 + 90  # the send returns 90 s after the pass `now`

        def slow_send():
            self.clock.t = sent_at
        self.fleet.on_send = slow_send
        for t in (NOW, NOW + 299):
            self.assertEqual(self.reap(t), [])
        self.assertEqual(self.fleet.sends(), [])
        self.assertEqual(self.reap(NOW + 300), [])
        self.assertEqual(len(self.fleet.sends()), 1)
        self.assertEqual(self.entry()['resent_at'], sent_at)
        # 15 minutes after the pass time of the send would be NOW + 1200, but the real send time was 90 s later.
        self.assertEqual(self.reap(NOW + 1200), [])
        self.assertEqual(self.reap(sent_at + 899), [])
        self.assertEqual(self.released, [])
        notices = self.reap(sent_at + 900)
        self.assertEqual(self.released, ['ctx_q'])
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertIn('quiet_ready ctx_q showed no turn 15 minutes after a resent brief: released', notices[0])
        self.assertIn('o/r#77 back to ready-for-agent', notices[0])
        self.assertEqual(self.edits, [['gh', 'issue', 'edit', '77', '--repo', 'o/r', '--add-label', 'ready-for-agent',
                                       '--remove-label', fw.ISSUE_CLAIM_LABEL]])
        self.assertEqual(self.entry()['done'], 'released')

    def test_a_brief_left_unsent_on_the_prompt_is_resent_then_released(self):
        self.fleet.screen = PASTED
        for t in (NOW, NOW + 150):
            self.reap(t)
        self.assertEqual(self.fleet.sends(), [])
        self.reap(NOW + 300)
        self.assertEqual(len(self.fleet.sends()), 1)
        self.reap(NOW + 899)
        self.assertEqual(self.released, [])
        notices = self.reap(NOW + 300 + 900)
        self.assertEqual(self.released, ['ctx_q'])
        self.assertEqual(len(notices), 1)
        self.assertEqual(len(self.fleet.sends()), 1)

    def test_a_tool_run_started_inside_the_old_echo_window_is_never_released(self):
        self.fleet.screen = LOST
        sent_at = NOW + 300 + 90

        def slow_send():
            self.clock.t = sent_at

        self.fleet.on_send = slow_send
        self.reap(NOW)
        self.reap(NOW + 300)
        self.assertEqual(self.entry()['resent_at'], sent_at)
        self.fleet.screen = TOOL  # at send time + 10 s, and it never changes again
        for t in range(int(sent_at) + 10, int(sent_at) + 20 * 60 + 1, 60):
            self.assertEqual(self.reap(t), [])
        self.assertEqual(self.released, [])
        self.assertEqual(self.entry()['done'], 'started')
        self.assertEqual(fw.reaper_owned(self.state), set())

    def test_busy_before_the_resend_closes_the_entry_for_good(self):
        for busy in (TOOL, SPINNER):
            self.setUp()
            self.reap(NOW)
            self.fleet.screen = busy
            self.reap(NOW + 60)
            self.assertEqual(self.entry()['done'], 'started')
            self.fleet.screen = IDLE
            for t in (NOW + 400, NOW + 2000):
                self.assertEqual(self.reap(t), [])
            self.assertEqual((self.fleet.sends(), self.released), ([], []))

    def test_a_fast_reply_after_the_resend_closes_the_entry(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        self.assertEqual(len(self.fleet.sends()), 1)
        self.fleet.screen = FINISHED
        self.reap(NOW + 360)
        self.assertEqual(self.entry()['done'], 'started')
        self.fleet.screen = IDLE
        self.assertEqual(self.reap(NOW + 3000), [])
        self.assertEqual(self.released, [])

    def test_gaps_keep_the_entry_and_its_timers(self):
        self.reap(NOW)
        timers = dict(self.entry())
        gaps = (
            lambda: self.reap(NOW + 100, rows=[row(_host_read=False)]),
            lambda: setattr(self.fleet, 'read_fails', True) or self.reap(NOW + 200),
            lambda: (setattr(self.fleet, 'read_fails', False), setattr(self.fleet, 'screen', 'loading...'),
                     self.reap(NOW + 250)),
        )
        for gap in gaps:
            gap()
            self.assertEqual(self.entry(), timers)
        self.assertEqual(self.fleet.sends(), [])
        self.fleet.screen = IDLE
        self.reap(NOW + 300)  # the countdown from the first idle pass resumes
        self.assertEqual(len(self.fleet.sends()), 1)

    def test_an_unknown_screen_creates_no_entry(self):
        self.fleet.screen = 'booting'
        self.reap(NOW)
        self.assertEqual(self.state['quiet_ready'], {})

    def test_cap_closes_an_entry_that_sees_only_unknown_screens(self):
        self.reap(NOW)
        self.fleet.screen = 'booting'
        self.reap(NOW + 1799)
        self.assertNotIn('done', self.entry())
        self.assertEqual(fw.reaper_owned(self.state), {'ctx_q'})
        self.assertEqual(self.reap(NOW + 1800), [])
        self.assertEqual(self.entry()['done'], 'cap')
        self.assertEqual(fw.reaper_owned(self.state), set())
        self.fleet.screen = IDLE
        self.reap(NOW + 4000)
        self.assertEqual((self.released, self.fleet.sends()), ([], []))

    def test_one_message_from_the_dispatch_closes_the_entry(self):
        self.reap(NOW)
        mail = [{'payload': json.dumps({'dispatchId': 'ctx_q'}), 'from': 'term_other'}]
        self.reap(NOW + 400, messages=mail)
        self.assertEqual(self.entry()['done'], 'mail')
        self.reap(NOW + 3000)
        self.assertEqual((self.released, self.fleet.sends()), ([], []))

    def test_mail_from_the_terminal_closes_the_entry(self):
        self.reap(NOW)
        self.reap(NOW + 400, messages=[{'from': 'term_q', 'payload': '{}'}])
        self.assertEqual(self.entry()['done'], 'mail')

    def test_an_orca_notice_alone_still_gets_the_resend_and_the_release(self):
        notice = {'id': 'msg_rest_5dcd453a94e529885e5732bd', 'from': 'term_q', 'payload': json.dumps({'dispatchId': 'ctx_q'}),
                  'subject': "Worker's brief may not have been submitted"}
        reply = {'id': 'msg_rest_re', 'from': 'term_q', 'payload': json.dumps({'dispatchId': 'ctx_q'}), 'subject': 'Re: x'}
        self.fleet.screen = LOST
        sent_at = NOW + 300
        self.reap(NOW, messages=[notice, reply])
        self.reap(NOW + 300, messages=[notice, reply])
        self.assertEqual(len(self.fleet.sends()), 1)
        self.assertNotIn('done', self.entry())
        self.reap(sent_at + 900, messages=[notice, reply])
        self.assertEqual(self.released, ['ctx_q'])

    def test_mail_for_another_dispatch_does_not(self):
        self.reap(NOW)
        self.reap(NOW + 400, messages=[{'payload': json.dumps({'dispatchId': 'ctx_x'}), 'from': 'term_other'}])
        self.assertNotIn('done', self.entry())

    def test_a_row_that_is_not_ready_closes_its_entry_and_creates_none(self):
        self.reap(NOW, rows=[row(state='running')])
        self.assertEqual(self.state['quiet_ready'], {})
        self.reap(NOW + 10)
        self.reap(NOW + 20, rows=[row(state='running')])
        self.assertEqual(self.entry()['done'], 'not_ready')

    def test_holds_take_no_action_at_the_release_time_then_the_next_clear_pass_releases(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        t = NOW + 300 + 900
        self.assertEqual(self.reap(t, holds_ok=False), [])
        self.state['done_hold'] = {'ctx_q': {'at': NOW}}
        self.assertEqual(self.reap(t + 10), [])
        self.assertEqual(self.released, [])
        self.state['done_hold'] = {}
        self.assertEqual(len(self.reap(t + 20)), 1)
        self.assertEqual(self.released, ['ctx_q'])

    def test_a_released_row_still_listed_ready_is_not_resent_or_released_again(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        self.reap(NOW + 1200)
        self.assertEqual(self.released, ['ctx_q'])
        for t in (NOW + 1300, NOW + 2500, NOW + 6000):
            self.assertEqual(self.reap(t), [])
        self.assertEqual((self.released, len(self.fleet.sends())), (['ctx_q'], 1))

    def test_a_failed_release_retries_and_a_failed_resend_retries(self):
        self.reap(NOW)
        with patch.object(fw, 'resend_brief', return_value=False):
            self.reap(NOW + 300)
        self.assertNotIn('resent_at', self.entry())
        self.reap(NOW + 360)
        self.assertIn('resent_at', self.entry())
        self.release_result = 'failed'
        self.assertEqual(self.reap(NOW + 360 + 900), [])
        self.assertNotIn('done', self.entry())
        self.release_result = 'closed'
        self.assertEqual(len(self.reap(NOW + 360 + 960)), 1)

    def test_a_dispatch_gone_from_a_good_inventory_leaves_the_book(self):
        self.reap(NOW)
        self.reap(NOW + 10, rows=[])
        self.assertEqual(self.state['quiet_ready'], {})

    def test_an_other_agent_row_is_never_booked(self):
        self.reap(NOW, rows=[row(agent='codex')])
        self.assertEqual(self.state['quiet_ready'], {})


class Wiring(unittest.TestCase):
    def test_reaper_owned_has_start_unknown_and_open_quiet_ready_only(self):
        state = {'start_unknown': {'ctx_s': {}}, 'quiet_ready': {'ctx_open': {'at': NOW}, 'ctx_done': {'done': 'released'}}}
        self.assertEqual(fw.reaper_owned(state), {'ctx_s', 'ctx_open'})

    def test_stall_pass_skips_an_open_quiet_ready_entry_and_acts_on_a_closed_one(self):
        from test_fleet_watch_stall import T0, WINDOW, base_worker, mark_own, stall_test_config
        own = base_worker(dispatchId='disp_own', agentTerminalHandle='term_own')
        quiet = {'term_own': int((T0 - 4 * WINDOW) * 1000)}

        def stops(book):
            calls = []
            fw.worker_stall_pass(
                stall_test_config(), mark_own({}, 'disp_own'), T0, [dict(own)], quiet,
                lambda *a: calls.append(a) or {}, act=lambda _argv: 0, head_of=lambda _w: 'sha1',
                holds_work=lambda _w: False, pr_list=lambda _repo: [],
                reaper=fw.reaper_owned({'quiet_ready': book}))
            return [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]

        self.assertEqual(stops({'disp_own': {'at': NOW}}), [])
        self.assertEqual(len(stops({'disp_own': {'at': NOW, 'done': 'cap'}})), 1)


class MainPass(unittest.TestCase):
    def test_a_failing_quiet_ready_phase_is_logged_and_the_state_is_still_saved(self):
        logs = []
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'config.json'
            state = Path(directory) / 'state.json'
            config.write_text(json.dumps(CONFIG))
            inventory = {'messages': [], 'workers': [], 'alive': {'run_1': True}, 'leads': {}}
            with isolated_main_env(directory), \
                    patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                    patch.object(fw, 'rpc', return_value={}), \
                    patch.object(fw, 'read_orca_inventory', return_value=inventory), \
                    patch.object(fw, 'environment_name_by_id', return_value={}), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'pr_notices', return_value=[]), \
                    patch.object(fw, 'usage_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None), \
                    patch.object(fw, 'log_fleet_watch', side_effect=logs.append), \
                    patch.object(fw, 'quiet_ready_reaper', side_effect=RuntimeError('boom')) as reaper:
                self.assertEqual(fw.main(), 0)
                self.assertTrue(state.exists())
                json.loads(state.read_text())
        self.assertEqual(reaper.call_count, 1)
        self.assertTrue(any(line.startswith('phase quiet_ready failed:') for line in logs), logs)


if __name__ == '__main__':
    unittest.main()
