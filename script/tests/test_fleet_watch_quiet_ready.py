"""#2137: a ready worker whose terminal stayed quiet since its start gets its brief again, then is released."""
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_fleet_watch_start_unknown import Base, CONFIG, NOW, Fleet, fw, local_row  # noqa: E402


class QuietReadyReaper(Base):
    def setUp(self):
        super().setUp()
        self.fleet = Fleet(briefs={'task_ctx_q': 'BRIEF TEXT'})
        self.released, self.edits, self.state = [], [], {}
        self.last = {'term_q': NOW}

    def reap(self, t, rows=None, messages=None):
        rows = rows if rows is not None else [local_row('ctx_q', state='ready', terminal='term_q',
                                                        _task_title='#77|fullstack-dev', _repo='o/r')]

        def release(row):
            self.released.append(row['dispatchId'])
            return 'closed'
        return fw.quiet_ready_reaper(CONFIG, self.state, t, rows, self.last, messages or [], self.fleet, release,
                                     act=lambda c: self.edits.append(c) or 0)

    def test_quiet_worker_gets_brief_at_5_minutes_then_release_after_15_more(self):
        self.assertEqual(self.reap(NOW), [])
        self.assertEqual(self.reap(NOW + 299), [])
        self.assertEqual(self.fleet.sends(), [])
        self.assertEqual(self.reap(NOW + 300), [])
        self.assertEqual(len(self.fleet.sends()), 1)
        self.assertIn('BRIEF TEXT', self.fleet.sends()[0])
        self.assertEqual(self.reap(NOW + 300 + 899), [])
        self.assertEqual(self.released, [])
        notices = self.reap(NOW + 300 + 900)
        self.assertEqual(self.released, ['ctx_q'])
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertIn('o/r#77 back to ready-for-agent', notices[0])
        self.assertEqual(self.reap(NOW + 5000), [])
        self.assertEqual(len(self.fleet.sends()), 1)
        self.assertEqual(self.released, ['ctx_q'])

    def test_output_change_means_it_started_and_it_is_never_resent(self):
        self.reap(NOW)
        self.last['term_q'] = (NOW + 60)
        self.reap(NOW + 61)
        self.reap(NOW + 4000)
        self.assertEqual(self.fleet.sends(), [])
        self.assertEqual(self.released, [])

    def test_output_a_minute_after_the_resend_cancels_the_release(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        self.last['term_q'] = (NOW + 361)
        self.assertEqual(self.reap(NOW + 4000), [])
        self.assertEqual(self.released, [])

    def test_the_resends_own_typing_does_not_count_as_started(self):
        self.reap(NOW)
        self.reap(NOW + 300)
        self.last['term_q'] = (NOW + 301)  # the brief and Enter echoed, nothing more
        self.assertEqual(self.reap(NOW + 310), [])
        notices = self.reap(NOW + 300 + 900)
        self.assertEqual(self.released, ['ctx_q'])
        self.assertIn('15 minutes after a resent brief', notices[0])

    def test_a_message_from_the_worker_means_it_started(self):
        mail = [{'type': 'status', 'from': 'term_q', 'payload': {}}]
        self.reap(NOW, messages=mail)
        self.reap(NOW + 4000, messages=mail)
        self.assertEqual(self.fleet.sends(), [])

    def test_a_message_naming_the_dispatch_means_it_started(self):
        by_dispatch = [{'type': 'ask', 'from': 'x', 'payload': {'dispatchId': 'ctx_q'}}]
        self.reap(NOW, messages=by_dispatch)
        self.reap(NOW + 4000, messages=by_dispatch)
        self.assertEqual(self.fleet.sends(), [])

    def test_only_a_ready_live_row_is_watched(self):
        running = [local_row('ctx_q', state='running', terminal='term_q')]
        done = [local_row('ctx_q', state='completed', terminal='term_q')]
        for rows in (running, done):
            self.reap(NOW, rows=rows)
            self.reap(NOW + 4000, rows=rows)
        self.assertEqual(self.fleet.sends(), [])
        self.assertEqual(self.state.get('quiet_ready') or {}, {})

    def test_unreadable_terminal_time_books_nothing(self):
        self.last.clear()
        self.reap(NOW)
        self.reap(NOW + 4000)
        self.assertEqual(self.fleet.sends(), [])

    def test_failed_resend_is_retried_next_pass(self):
        self.fleet.fail.add(('orchestration', 'dispatch-show'))
        self.reap(NOW)
        self.reap(NOW + 300)
        self.assertEqual(self.fleet.sends(), [])
        self.fleet.fail.clear()
        self.reap(NOW + 360)
        self.assertEqual(len(self.fleet.sends()), 1)

    def test_a_pass_without_an_output_time_keeps_the_countdown(self):
        self.reap(NOW)
        saved = dict(self.last)
        self.last.clear()
        self.reap(NOW + 120)
        self.last.update(saved)
        self.reap(NOW + 300)
        self.assertEqual(len(self.fleet.sends()), 1)

    def test_a_row_that_left_the_list_is_forgotten(self):
        self.reap(NOW)
        self.reap(NOW + 10, rows=[])
        self.assertEqual(self.state['quiet_ready'], {})


if __name__ == '__main__':
    unittest.main()
