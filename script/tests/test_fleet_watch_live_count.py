"""Live count (#1781): a gone remote dispatch is not live, and a worker question nobody answered is raised."""
import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_live_count', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

NOW = 1_000_000.0


def remote_row(dispatch, host='niteking'):
    return {'dispatchId': dispatch, 'state': 'ready', 'host': host, 'asOf': '2026-11-24T10:00:00Z'}


def host_rpc(terminals_by_host, shown_by_dispatch, calls=None):
    def call(*args):
        if calls is not None:
            calls.append(args)
        env = args[args.index('--environment') + 1]
        if args[:2] == ('terminal', 'list'):
            return {'terminals': [{'handle': h} for h in terminals_by_host[env]]}
        if args[:2] == ('orchestration', 'worker-show'):
            return {'worker': shown_by_dispatch[args[args.index('--dispatch') + 1]]}
        raise AssertionError(args)
    return call


class GoneRemoteDispatch(unittest.TestCase):
    def setUp(self):
        self.gone = remote_row('ctx_gone')
        self.alive = remote_row('ctx_alive')
        self.rpc = host_rpc(
            {'niteking': ['term_alive']},
            {'ctx_gone': {'dispatchId': 'ctx_gone'}, 'ctx_alive': {'dispatchId': 'ctx_alive', 'terminal': 'term_alive'}},
        )

    def test_ready_row_without_terminal_on_host_is_not_live_and_reported(self):
        state = {}
        notices = fw.gone_remote_dispatch_notices([self.gone, self.alive], state, self.rpc)
        self.assertTrue(fw.worker_row_is_live(self.alive))
        self.assertFalse(fw.worker_row_is_live(self.gone))
        self.assertEqual(fw.active_worker_count([self.gone, self.alive]), 1)
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertIn('ctx_gone', notices[0])
        self.assertIn('release-worker.sh --live ctx_gone', notices[0])
        self.assertNotIn('worker-stop', notices[0])

    def test_reported_once_per_dispatch(self):
        state = {}
        fw.gone_remote_dispatch_notices([self.gone], state, self.rpc)
        self.assertEqual(fw.gone_remote_dispatch_notices([self.gone], state, self.rpc), [])
        self.assertFalse(fw.worker_row_is_live(self.gone))

    def test_unreadable_terminal_list_leaves_row_live(self):
        def broken(*args):
            raise fw.OrcaReadError('orca CLI failed')
        notices = fw.gone_remote_dispatch_notices([self.gone], {}, broken)
        self.assertEqual(notices, [])
        self.assertTrue(fw.worker_row_is_live(self.gone))


def ask(mid, dispatch, kind='question', subject='Which option?', handled=False):
    return {'id': mid, 'type': kind, 'from': 'term_' + dispatch, 'to': 'run:run_1', 'subject': subject,
            'handled': handled, 'payload': {'dispatchId': dispatch}}


def reply(mid, dispatch):
    return {'id': mid, 'type': 'status', 'from': 'peer:coordinator', 'to': 'dispatch:' + dispatch,
            'subject': 'Answer', 'handled': False}


def live_worker(dispatch):
    return {'dispatchId': dispatch, 'dispatchStatus': 'running', 'terminalState': 'active',
            'terminal': 'term_' + dispatch, 'projection': {'host': {'id': 'local'}}}


class UnansweredAsk(unittest.TestCase):
    def test_waits_five_minutes_then_urgent_once_quoting_id_and_subject(self):
        state, workers = {}, [live_worker('d1')]
        messages = [ask('msg_q1', 'd1', 'escalation', 'Blocked: fixture needs a decision')]
        self.assertEqual(fw.unanswered_ask_notices(state, NOW, messages, workers), [])
        self.assertEqual(fw.unanswered_ask_notices(state, NOW + 299, messages, workers), [])
        notices = fw.unanswered_ask_notices(state, NOW + 300, messages, workers)
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertIn('msg_q1', notices[0])
        self.assertIn('Blocked: fixture needs a decision', notices[0])
        self.assertEqual(fw.unanswered_ask_notices(state, NOW + 5000, messages, workers), [])

    def test_a_handled_ask_alone_is_not_an_answer(self):
        # #1947 reverses #1838: inbox `handled` only means the coordinator read the ask. msg_3081496fe0f5 was
        # handled with no reply and its worker waited about 50 minutes. An answer is a reply, a thread reply or
        # an answer_conflict record.
        state, workers = {}, [live_worker('d1')]
        messages = [ask('msg_q1', 'd1', handled=True)]
        fw.unanswered_ask_notices(state, NOW, messages, workers)
        notices = fw.unanswered_ask_notices(state, NOW + 300, messages, workers)
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertEqual(fw.waiting_on_coordinator(state, workers), {'d1'})

    def test_an_ask_recorded_by_answer_conflict_has_an_answer(self):
        state, workers = {}, [live_worker('d1')]
        messages = [ask('msg_q1', 'd1'), ask('msg_q2', 'd1')]
        fw.unanswered_ask_notices(state, NOW, messages, workers, answered={'msg_q1'})
        notices = fw.unanswered_ask_notices(state, NOW + 900, messages, workers, answered={'msg_q1'})
        self.assertEqual(len(notices), 1)
        self.assertIn('msg_q2', notices[0])

    def test_answered_asks_file_is_read_and_a_missing_file_is_empty(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / 'answered-asks.txt'
            self.assertEqual(fw.read_answered_asks(path), set())
            path.write_text('msg_a\n\nmsg_b\n')
            self.assertEqual(fw.read_answered_asks(path), {'msg_a', 'msg_b'})

    def test_reply_to_the_worker_clears_it(self):
        state, workers = {}, [live_worker('d1')]
        messages = [ask('msg_q1', 'd1')]
        fw.unanswered_ask_notices(state, NOW, messages, workers)
        messages = [reply('msg_r1', 'd1')] + messages
        self.assertEqual(fw.unanswered_ask_notices(state, NOW + 2000, messages, workers), [])

    def test_reply_id_threaded_to_the_ask_clears_it(self):
        # Shape of `orca orchestration reply --id msg_q1`: 'Re: Question', thread id is the ask id,
        # sent to the asker's own handle rather than dispatch:<id>.
        state, workers = {}, [live_worker('d1')]
        messages = [ask('msg_q1', 'd1', 'question')]
        threaded = {'id': 'msg_r2', 'type': 'status', 'from': 'term_coordinator', 'to': 'dispatch:other',
                    'subject': 'Re: Question', 'threadId': 'msg_q1', 'handled': False}
        messages = [threaded] + messages
        fw.unanswered_ask_notices(state, NOW, messages, workers)
        self.assertEqual(fw.unanswered_ask_notices(state, NOW + 2000, messages, workers), [])
        self.assertTrue(state['open_asks']['msg_q1']['answered'])
        self.assertEqual(fw.waiting_on_coordinator(state, workers), set())

    def full_reply_inbox(self):
        # `orca orchestration inbox --full` row for `orca orchestration reply --id msg_q1`, as Orca returns it.
        return {'messages': [
            {'id': 'msg_r3', 'from_handle': 'run:run_1', 'to_handle': 'dispatch:d1', 'subject': 'Re: Question',
             'type': 'status', 'thread_id': 'msg_q1', 'payload': None, 'read': 1},
            {'id': 'msg_q1', 'from_handle': 'term_d1', 'to_handle': 'run:run_1', 'type': 'question',
             'thread_id': 'msg_q1', 'payload': '{"dispatchId": "d1"}', 'read': 1}]}

    def test_direct_orca_reply_already_in_the_inbox_clears_it(self):
        # #2403: the coordinator answered with `orca orchestration reply --id` before fleet-watch first saw the ask.
        # The concise inbox has no thread id and the reply predates the ask's first pass, so only the --full read
        # links it.
        state, workers = {}, [live_worker('d1')]
        concise_reply = {'id': 'msg_r3', 'type': 'status', 'from': 'run:run_1', 'to': 'dispatch:d1',
                         'subject': 'Re: Question', 'handled': True}
        messages = [concise_reply, ask('msg_q1', 'd1')]
        calls = []
        def rpc(*args):
            calls.append(args)
            return self.full_reply_inbox()
        with mock.patch.object(fw, 'rpc', rpc):
            read = fw.read_inbox_reply_threads
            self.assertEqual(fw.unanswered_ask_notices(state, NOW, messages, workers, read_threads=read), [])
            self.assertEqual(calls, [])  # no --full read before an ask is due
            self.assertEqual(fw.unanswered_ask_notices(state, NOW + 300, messages, workers, read_threads=read), [])
            self.assertEqual(fw.unanswered_ask_notices(state, NOW + 900, messages, workers, read_threads=read), [])
        self.assertEqual(calls, [('orchestration', 'inbox', '--limit', '5000', '--full')])
        self.assertTrue(state['open_asks']['msg_q1']['answered'])
        self.assertEqual(fw.waiting_on_coordinator(state, workers), set())

    def test_thread_message_from_the_asker_itself_is_no_answer(self):
        state, workers = {}, [live_worker('d1')]
        own = {'messages': [{'id': 'msg_f1', 'from_handle': 'term_d1', 'type': 'status', 'thread_id': 'msg_q1'}]}
        with mock.patch.object(fw, 'rpc', lambda *args: own):
            fw.unanswered_ask_notices(state, NOW, [ask('msg_q1', 'd1')], workers, read_threads=fw.read_inbox_reply_threads)
            notices = fw.unanswered_ask_notices(state, NOW + 300, [ask('msg_q1', 'd1')], workers,
                                                read_threads=fw.read_inbox_reply_threads)
        self.assertEqual(len(notices), 1)

    def test_failed_thread_read_still_raises_the_ask(self):
        state, workers = {}, [live_worker('d1')]
        def broken():
            raise fw.OrcaReadError('timeout')
        fw.unanswered_ask_notices(state, NOW, [ask('msg_q1', 'd1')], workers, read_threads=broken)
        notices = fw.unanswered_ask_notices(state, NOW + 300, [ask('msg_q1', 'd1')], workers, read_threads=broken)
        self.assertEqual(len(notices), 1)

    def test_failed_thread_read_is_retried_until_it_finds_the_reply(self):
        for failure in (fw.OrcaReadError('timeout'), None):
            state, workers = {}, [live_worker('d1')]
            reads = [failure, failure, {'msg_q1': {'run:run_1'}}]
            def read():
                result = reads.pop(0)
                if isinstance(result, Exception):
                    raise result
                return result
            messages = [ask('msg_q1', 'd1')]
            def run(at):
                return fw.unanswered_ask_notices(state, at, messages, workers, read_threads=read)
            run(NOW)
            self.assertEqual(len(run(NOW + 300)), 1)
            self.assertEqual(run(NOW + 600), [])
            self.assertEqual(run(NOW + 900), [])
            self.assertTrue(state['open_asks']['msg_q1']['answered'])
            self.assertEqual(run(NOW + 1200), [])
            self.assertEqual(reads, [])

    def test_rejected_worker_done_does_not_settle_the_ask(self):
        # Both shapes: the concise view shows only Orca's body, the full view also marks the payload.
        shapes = (
            {'body': 'Orca rejected this worker_done: worker_done requires taskId.', 'payload': {'dispatchId': 'd1'}},
            {'payload': {'dispatchId': 'd1', '_orcaLifecycleRejection': {'code': 'worker_identity_changed'}}},
        )
        for shape in shapes:
            state, workers = {}, [live_worker('d1')]
            done = dict({'id': 'msg_d1', 'type': 'worker_done', 'from': 'term_d1', 'to': 'run:run_1'}, **shape)
            messages = [done, ask('msg_q1', 'd1')]
            fw.unanswered_ask_notices(state, NOW, messages, workers)
            self.assertEqual(len(fw.unanswered_ask_notices(state, NOW + 300, messages, workers)), 1, shape)

    def test_ask_from_a_dispatch_that_sent_worker_done_is_settled(self):
        state, workers = {}, [live_worker('d1')]
        done = {'id': 'msg_d1', 'type': 'worker_done', 'from': 'term_d1', 'to': 'run:run_1',
                'subject': 'done', 'handled': False, 'payload': {'dispatchId': 'd1'}}
        messages = [done, ask('msg_q1', 'd1')]
        fw.unanswered_ask_notices(state, NOW, messages, workers)
        self.assertEqual(fw.unanswered_ask_notices(state, NOW + 2000, messages, workers), [])

    def test_worker_done_older_than_the_ask_does_not_settle_it(self):
        # A bounced worker_done keeps the worker going; its later ask still needs an answer (newest first inbox).
        state, workers = {}, [live_worker('d1')]
        done = {'id': 'msg_d1', 'type': 'worker_done', 'from': 'term_d1', 'to': 'run:run_1',
                'subject': 'done', 'handled': True, 'payload': {'dispatchId': 'd1'}}
        messages = [ask('msg_q1', 'd1'), done]
        fw.unanswered_ask_notices(state, NOW, messages, workers)
        self.assertEqual(len(fw.unanswered_ask_notices(state, NOW + 300, messages, workers)), 1)

    def test_gone_worker_is_not_raised(self):
        state = {}
        messages = [ask('msg_q1', 'd1')]
        fw.unanswered_ask_notices(state, NOW, messages, [])
        self.assertEqual(fw.unanswered_ask_notices(state, NOW + 2000, messages, []), [])


class WorkOrderSplit(unittest.TestCase):
    def test_line_splits_working_and_waiting_on_coordinator(self):
        config = {'work_order': {'min_active': 3, 'target_workers': 8}}
        workers = [live_worker('d1'), live_worker('d2'), live_worker('d3')]
        state = {}
        fw.unanswered_ask_notices(state, NOW, [ask('msg_q1', 'd2')], workers)
        line = fw.work_order_supply_line(config, NOW, workers, 5, waiting=fw.waiting_on_coordinator(state, workers))
        self.assertEqual(line, 'work order: 3 live (2 working, 1 waiting on coordinator), supply 5')


class RealCount(unittest.TestCase):
    """The printed count is check-fleet-status.py's real count; Orca's rows only back it up (#2022)."""

    def setUp(self):
        fw._REAL_COUNT_CACHE.clear()
        self.addCleanup(fw._REAL_COUNT_CACHE.clear)

    def with_command(self, command):
        patcher = mock.patch.dict(os.environ, {'FLEET_WATCH_REAL_COUNT_COMMAND': command})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_real_count_reads_the_command(self):
        self.with_command('echo 5')
        self.assertEqual(fw.real_live_count(), 5)

    def test_unreadable_command_gives_none(self):
        for command in ('false', 'echo not-a-number', 'no-such-command-xyz'):
            fw._REAL_COUNT_CACHE.clear()
            self.with_command(command)
            self.assertIsNone(fw.real_live_count(), command)

    def test_supply_line_prints_the_real_count_not_the_orca_rows(self):
        self.with_command('echo 1')
        config = {'work_order': {'min_active': 3, 'target_workers': 8}}
        workers = [live_worker('d1'), live_worker('d2'), live_worker('d3')]
        state = {}
        fw.unanswered_ask_notices(state, NOW, [ask('msg_q1', 'd2')], workers)
        line = fw.work_order_supply_line(config, NOW, workers, 5, waiting=fw.waiting_on_coordinator(state, workers))
        self.assertEqual(line, 'work order: 1 live (0 working, 1 waiting on coordinator), supply 5')

    def test_supply_line_keeps_the_orca_count_when_the_real_count_is_unreadable(self):
        self.with_command('false')
        config = {'work_order': {'min_active': 3, 'target_workers': 8}}
        workers = [live_worker('d1'), live_worker('d2')]
        self.assertEqual(fw.work_order_supply_line(config, NOW, workers, 0),
                         'work order: 2 live (2 working, 0 waiting on coordinator), supply 0')

    def test_status_notice_and_waste_parts_print_the_real_count(self):
        self.with_command('echo 3')
        config = {'work_order': {'min_active': 3, 'target_workers': 8}}
        workers = [live_worker('d%d' % n) for n in range(6)]
        self.assertEqual(fw.pass_waste_parts(workers)[0], 'live=3')
        with mock.patch.object(fw, 'work_order_keeps_target', return_value=True):
            self.assertEqual(fw.work_order_status_notice(config, {}, NOW, workers, 1), 'work order: 3 of 8 live, started 1')


if __name__ == '__main__':
    unittest.main()
