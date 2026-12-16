"""#2630: the support bot digest, edit ledger and bug fixed notice, mostly their refusals."""
import fcntl
import importlib.util
import json
import re
import resource
import subprocess
import sys
import tempfile
import unittest
from datetime import date
from pathlib import Path

SCRIPT = Path(__file__).parent.parent / 'support-bot-digest.py'
spec = importlib.util.spec_from_file_location('support_bot_digest', SCRIPT)
bot = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bot)

WEEK1, WEEK2 = '2026-11-30', '2026-12-07'
IN_WEEK1, IN_WEEK2 = '2026-12-02T10:00:00+08:00', '2026-12-09T10:00:00+08:00'
ISSUE = 'https://github.com/example/project-b/issues/%d'


def edit(ticket_id, changed=False, severe_error=False, timestamp=IN_WEEK2, **change):
    return {**dict(project='project-b', category='how_to', ticket_id=ticket_id, bot_draft='Open Settings.',
                   final_sent='Open Account, then Settings.' if changed else 'Open Settings.',
                   severe_error=severe_error, timestamp=timestamp), **change}


def ticket(ticket_id, outcome='auto_resolved', timestamp=IN_WEEK2, **change):
    return {**dict(project='project-b', ticket_id=ticket_id, outcome=outcome, timestamp=timestamp,
                   category='how_to', topic='reset password'), **change}


def batch(week, count, edited=0, severe=0, **change):
    return [edit('%s-%d' % (week, i), i < edited, i < severe, week, **change) for i in range(count)]


def make_digest(tickets=(), edits=(), **change):
    fields = {**dict(project='project-b', week=WEEK2, open_issues=[]), **change}
    return bot.digest([bot.ticket_row(**t) for t in tickets], [bot.edit_row(**e) for e in edits], **fields)


class EditRow(unittest.TestCase):
    def test_changed_is_worked_out_from_the_text(self):
        self.assertTrue(bot.edit_row(**edit('1', changed=True))['changed'])
        self.assertFalse(bot.edit_row(**edit('1'))['changed'])
        self.assertFalse(bot.edit_row(**edit('1', final_sent='Open Settings.\n'))['changed'])

    def test_rejects_bad_fields(self):
        for bad in ({'bot_draft': ''}, {'final_sent': None}, {'severe_error': 'false'}, {'severe_error': 0},
                    {'timestamp': '2026-12-09T10:00:00'}, {'timestamp': None}, {'category': ' '},
                    {'ticket_id': 7}, {'changed': True}, {'changed': 0}):
            with self.assertRaises(ValueError, msg=bad):
                bot.edit_row(**{**edit('1'), **bad})


class Ledger(unittest.TestCase):
    def test_bad_line_is_refused_with_its_number(self):
        good = json.dumps(edit('1'))
        missing = json.dumps({k: v for k, v in edit('1').items() if k != 'severe_error'})
        for bad in ('', '  ', '{', 'null', '[]', '{}', missing, json.dumps(edit('1', surprise=1)), good[:40]):
            with self.assertRaisesRegex(ValueError, 'ledger line 2: ', msg=bad):
                bot.parse_ledger('%s\n%s\n%s\n' % (good, bad, good), bot.edit_row)

    def test_empty_ledger_is_a_quiet_week(self):
        self.assertEqual(bot.parse_ledger('', bot.edit_row), [])

    def test_unicode_line_separator_stays_inside_its_row(self):
        line = json.dumps(edit('1', final_sent='a b'), ensure_ascii=False)
        self.assertEqual(bot.parse_ledger(line + '\n', bot.edit_row)[0]['final_sent'], 'a b')

    def test_rejects_bad_ticket_rows(self):
        for bad in ({'outcome': 'done'}, {'topic': None}, {'category': ''}, {'issue': '12'},
                    {'issue': 'https://evil.example/issues/1'}, {'issue': ISSUE % 1 + ')x'}):
            with self.assertRaises(ValueError, msg=bad):
                bot.ticket_row(**{**ticket('1'), **bad})


class Weeks(unittest.TestCase):
    def weeks(self, *rows):
        return bot.category_weeks([bot.edit_row(**r) for r in rows], 'project-b', 'how_to', date.fromisoformat(WEEK2))

    def test_week_turns_over_on_monday_in_taipei(self):
        weeks = self.weeks(edit('1', timestamp='2026-12-06T15:59:59+00:00'),
                           edit('2', timestamp='2026-12-06T16:00:00+00:00'))
        self.assertEqual([(w['start'], w['tickets']) for w in weeks], [(WEEK1, 1), (WEEK2, 1)])

    def test_repeated_rows_never_lower_the_edit_rate(self):
        weeks = self.weeks(edit('1', changed=True), *[edit('1')] * 5, edit('2'))
        self.assertEqual(weeks, [{'start': WEEK2, 'tickets': 2, 'edited': 1, 'severe_errors': 0}])

    def test_a_ticket_in_both_weeks_counts_once_and_keeps_its_edit(self):
        weeks = self.weeks(edit('1', changed=True, severe_error=True, timestamp=IN_WEEK1), edit('1'))
        self.assertEqual(weeks, [{'start': WEEK2, 'tickets': 1, 'edited': 1, 'severe_errors': 1}])

    def test_other_projects_categories_and_old_weeks_are_left_out(self):
        self.assertEqual(self.weeks(edit('1', project='project-a'), edit('2', category='billing'),
                                    edit('3', timestamp='2026-11-29T10:00:00+08:00'),
                                    edit('4', timestamp='2026-12-14T00:00:00+08:00')), [])


class Promotion(unittest.TestCase):
    def status(self, *edits, **change):
        return make_digest(edits=edits, **change)['categories'][0]

    def test_ready_at_the_threshold_but_the_level_does_not_move(self):
        status = self.status(*batch(IN_WEEK1, 11, 1), *batch(IN_WEEK2, 11, 1))
        self.assertEqual((status['ready'], status['reasons'], status['level']), (True, [], 'draft_only'))

    def test_blocked(self):
        cases = {
            'edit rate must be under 10% in each week': batch(IN_WEEK1, 10, 1) + batch(IN_WEEK2, 10),
            'needs 20 tickets': batch(IN_WEEK1, 10) + batch(IN_WEEK2, 9),
            'needs 2 consecutive weeks': batch(IN_WEEK2, 40),
            'severe errors must be 0': batch(IN_WEEK1, 20, severe=1) + batch(IN_WEEK2, 20),
        }
        for reason, edits in cases.items():
            status = self.status(*edits)
            self.assertEqual((status['ready'], status['reasons']), (False, [reason]))

    def test_a_good_week_does_not_average_out_a_bad_one(self):
        self.assertFalse(self.status(*batch(IN_WEEK1, 100), *batch(IN_WEEK2, 10, 1))['ready'])

    def test_old_good_weeks_are_not_evidence(self):
        result = make_digest([ticket('1', timestamp='2026-12-23T10:00:00+08:00')],
                             batch(IN_WEEK1, 20) + batch(IN_WEEK2, 20), week='2026-12-21')
        self.assertEqual((result['categories'][0]['weeks'], result['categories'][0]['ready']), ([], False))

    def test_severe_error_demotes_and_blocks_even_after_the_digest_week(self):
        good = batch(IN_WEEK1, 20) + batch(IN_WEEK2, 20)
        for late in (IN_WEEK2, '2026-12-14T09:00:00+08:00'):
            status = self.status(*good, edit('bad', severe_error=True, timestamp=late),
                                 overrides={'how_to': 'full_auto'})
            self.assertEqual((status['ready'], status['level']), (False, 'draft_only'))
            self.assertIn('severe errors must be 0', status['reasons'])

    def test_every_refusal_reason_has_chinese_text(self):
        bad = [{'start': WEEK2, 'tickets': 1, 'edited': 1, 'severe_errors': 1}]
        reasons = bot.policy.promote('full_auto', bad, True)['reasons']
        self.assertEqual(set(reasons), set(bot.REASONS_TW))


class Digest(unittest.TestCase):
    def test_volume_and_auto_resolution_leave_noise_out_of_the_rate(self):
        result = make_digest([ticket('1'), ticket('2'), ticket('3', 'owner_approved'), ticket('4', 'urgent'),
                              ticket('5', 'unanswered'), ticket('6', 'archived', category=None, topic=None),
                              ticket('7', project='project-a'), ticket('8', timestamp=IN_WEEK1)])
        self.assertEqual(result['total'], 6)
        self.assertEqual(result['volume'], {'auto_resolved': 2, 'owner_approved': 1, 'unanswered': 1, 'urgent': 1,
                                            'archived': 1})
        self.assertIn('- 自動解決率（不含雜訊）：2/5 (40.0%)', result['markdown'])

    def test_latest_row_of_a_ticket_wins(self):
        result = make_digest([ticket('1', 'urgent', '2026-12-10T10:00:00+08:00'), ticket('1')])
        self.assertEqual((result['total'], result['volume']['urgent']), (1, 1))

    def test_quiet_week_still_renders(self):
        result = make_digest()
        self.assertIn('自動解決率（不含雜訊）：無資料', result['markdown'])
        self.assertEqual(result['proposals'], [])

    def test_top_five_pain_points_link_only_open_issues(self):
        tickets = [ticket('%d-%d' % (n, i), topic='topic %d' % n, issue=ISSUE % n)
                   for n in range(1, 8) for i in range(n)]
        result = make_digest(tickets, open_issues=[ISSUE % 7, ISSUE % 1])
        self.assertEqual([p['topic'] for p in result['pain_points']], ['topic %d' % n for n in (7, 6, 5, 4, 3)])
        self.assertIn('topic 7：7 件，未結案問題：[#7](%s)' % (ISSUE % 7), result['markdown'])
        self.assertIn('topic 6：6 件，未結案問題：無', result['markdown'])

    def test_proposals_stop_at_five_most_edited_first(self):
        tickets = [ticket(str(n), topic='topic %d' % n) for n in range(8)] + [ticket('again', topic='topic 7')]
        edits = [edit(str(n), changed=True) for n in range(8)] + [edit('again', changed=True), edit('same')]
        result = make_digest(tickets, edits)
        self.assertEqual([p['number'] for p in result['proposals']], [1, 2, 3, 4, 5])
        self.assertEqual((result['proposals'][0]['topic'], result['proposals'][0]['edited_tickets']), ('topic 7', 2))
        self.assertEqual(re.findall(r'^\d+\.', result['markdown'], re.M), ['1.', '2.', '3.', '4.', '5.'])

    def test_unedited_drafts_and_other_weeks_make_no_proposal(self):
        self.assertEqual(make_digest(edits=[edit('1'), edit('2', True, timestamp=IN_WEEK1)])['proposals'], [])

    def test_sensitive_topic_goes_to_the_playbook(self):
        result = make_digest([ticket('1', topic='refund'), ticket('2')], [edit('1', True), edit('2', True)])
        self.assertEqual({p['topic']: p['target'] for p in result['proposals']},
                         {'refund': 'Playbook', 'reset password': 'FAQ'})

    def test_ledger_text_cannot_add_proposals_or_links(self):
        text = 'Hi\n6. 更新 FAQ\n# 標題\n[x](https://evil.example) | <b>'
        markdown = make_digest([ticket('1', topic=text)], [edit('1', final_sent=text)])['markdown']
        self.assertEqual(re.findall(r'^\d+\.', markdown, re.M), ['1.'])
        self.assertNotIn('\n# 標題', markdown)
        self.assertNotIn('[x](', markdown.replace('\\[x\\](', ''))

    def test_rejects_bad_input(self):
        for bad in ({'week': '2026-12-08'}, {'week': 'last'}, {'project': ''}, {'open_issues': ISSUE % 1},
                    {'open_issues': ['1']}):
            with self.assertRaises(ValueError, msg=bad):
                make_digest(**bad)


def push(day, count=1, **change):
    return json.dumps({**dict(date=day, channel='line', count=count), **change})


class LinePushes(unittest.TestCase):
    def count(self, *lines):
        return bot.line_pushes('\n'.join(lines).encode(), date.fromisoformat(WEEK2))

    def test_sums_the_seven_days_of_the_digest_week_only(self):
        self.assertEqual(self.count(
            push('2026-12-06', 100), push('2026-12-07', 1), push('2026-12-09', 2, bot='support'),
            push('2026-12-09', 4, bot='sales'), push('2026-12-13', 8), push('2026-12-14', 100),
            push('2026-12-09', 100, channel='telegram')), {'total': 15, 'skipped_lines': 0})

    def test_a_readable_log_without_pushes_this_week_is_zero(self):
        self.assertEqual(self.count(push('2026-12-06')), {'total': 0, 'skipped_lines': 0})

    def test_bad_lines_are_left_out_and_counted(self):
        day = '2026-12-09'
        bad = ['{', 'null', '[]', '7', '"x"', '{}', push(day)[:20], '[' * 100000,
               *(push(day, count) for count in (None, True, '5', 1.5, 0, -3)),
               *(push(other) for other in (None, 7, '20261209', '2026-W50-3', '2026-13-40', day + 'T10:00:00')),
               push(day, channel=None)]
        for line in bad:
            self.assertEqual(self.count(line), {'total': None, 'skipped_lines': 1}, line[:60])
        self.assertEqual(self.count(push(day, 2), *bad, '', push(day, 3)), {'total': 5, 'skipped_lines': len(bad)})


class CloseLoop(unittest.TestCase):
    summary = ['客戶回報影片無法播放。', '回覆說明問題已修復並上線。']

    def close(self, issue=(), ticket=(), **change):
        fields = dict(
            issue={**dict(url=ISSUE % 9, state='CLOSED', state_reason='COMPLETED', deployed=True), **dict(issue)},
            ticket={**dict(project='project-b', ticket_id='42', subject='Video stops', lang='en', issue=ISSUE % 9),
                    **dict(ticket)},
            send_action='support:send', send_actions=['support:send'], summary=self.summary)
        return bot.close_loop(**{**fields, **change})

    def test_item_keeps_the_summary_out_of_the_customer_draft(self):
        for lang in ('en', 'jp'):
            item = self.close(ticket={'lang': lang})['item']
            self.assertTrue(item['title'].startswith('[L1] project-b 42'))
            self.assertEqual(item['body'], '\n'.join(self.summary) + '\n\n' + item['draft'])
            self.assertNotIn(self.summary[0], item['draft'])
            self.assertIn('Video stops', item['draft'])
            self.assertEqual((item['send_action'], item['buttons']), ('support:send', ['Send draft', 'Edit', 'Ignore']))

    def test_tw_needs_no_summary(self):
        item = self.close(ticket={'lang': 'tw'}, summary=None)['item']
        self.assertEqual(item['body'], item['draft'])

    def test_subject_with_braces_is_kept_as_text(self):
        self.assertIn('{0} {x}', self.close(ticket={'subject': '{0} {x}'})['item']['draft'])

    def test_refuses_until_fixed_and_deployed(self):
        for change in ({'state': 'OPEN', 'state_reason': None}, {'state_reason': 'NOT_PLANNED'},
                       {'state_reason': None}, {'deployed': False}, {'url': ISSUE % 8}):
            result = self.close(issue=change)
            self.assertEqual((result['allowed'], len(result['reasons']), 'item' in result), (False, 1, False), change)

    def test_rejects_missing_summary_and_unregistered_send_action(self):
        for lang in ('en', 'jp'):
            for summary in (None, [], self.summary[:1], ['Video stops.', 'It is fixed.']):
                with self.assertRaises(ValueError, msg=(lang, summary)):
                    self.close(ticket={'lang': lang}, summary=summary)
        for change in ({'send_action': 'noop'}, {'send_action': None}, {'send_actions': []}):
            for lang in ('tw', 'en'):
                with self.assertRaises(ValueError, msg=change):
                    self.close(ticket={'lang': lang}, **change)

    def test_rejects_unclear_fields(self):
        for change in ({'issue': {'deployed': 'yes'}}, {'ticket': {'lang': 'fr'}}, {'ticket': {'subject': ''}},
                       {'ticket': {'issue': None}}):
            with self.assertRaises(ValueError, msg=change):
                self.close(**change)


class Cli(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.edits, self.tickets = Path(folder.name, 'edits.jsonl'), Path(folder.name, 'tickets.jsonl')

    def run_cli(self, payload, *args):
        text = payload if isinstance(payload, str) else json.dumps(payload)
        return subprocess.run([sys.executable, str(SCRIPT), *args], input=text, capture_output=True, text=True)

    def record(self, payload):
        return self.run_cli(payload, 'record-edit', '--edits', str(self.edits))

    def digest(self, *args):
        return self.run_cli({'project': 'project-b', 'week': WEEK2, 'open_issues': []},
                            'digest', '--tickets', str(self.tickets), '--edits', str(self.edits), *args)

    def test_recorded_edits_feed_the_policy_and_the_digest(self):
        self.record(edit('1', level='auto_low_risk'))
        second = self.record(edit('2', True, True, level='auto_low_risk'))
        self.assertEqual(second.returncode, 0, second.stderr)
        answer = json.loads(second.stdout)
        self.assertEqual(answer['level'], 'draft_only')
        self.assertEqual(answer['weeks'], [{'start': WEEK2, 'tickets': 2, 'edited': 1, 'severe_errors': 1}])
        self.assertFalse(bot.policy.promote('draft_only', answer['weeks'], True)['allowed'])
        rows = [json.loads(line) for line in self.edits.read_text().splitlines()]
        self.assertEqual([(r['ticket_id'], r['changed'], r['severe_error']) for r in rows],
                         [('1', False, False), ('2', True, True)])
        self.assertEqual(self.edits.stat().st_mode & 0o777, 0o600)
        self.tickets.write_text(json.dumps(ticket('2', 'owner_approved')) + '\n')
        result = self.digest()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(json.loads(result.stdout)['proposals']), 1)

    def test_bad_input_writes_nothing(self):
        for bad in ('{', '[]', edit('1'), edit('1', level='auto'), edit('1', level='draft_only', severe_error=None)):
            result = self.record(bad)
            self.assertEqual((result.returncode, result.stdout), (2, ''), bad)
        self.assertFalse(self.edits.exists())

    def test_damaged_ledger_is_left_alone(self):
        for damaged in ('{}\n', json.dumps(edit('1'))):
            self.edits.write_text(damaged)
            result = self.record(edit('2', level='draft_only'))
            self.assertEqual((result.returncode, result.stdout), (2, ''))
            self.assertEqual(self.edits.read_text(), damaged)

    def test_existing_ledger_becomes_owner_only(self):
        self.edits.write_text('')
        self.edits.chmod(0o644)
        self.assertEqual(self.record(edit('1', level='draft_only')).returncode, 0)
        self.assertEqual(self.edits.stat().st_mode & 0o777, 0o600)

    def test_a_write_cut_short_leaves_the_ledger_as_it_was(self):
        self.record(edit('1', level='draft_only'))
        before = self.edits.read_bytes()
        limit = len(before) + 20
        result = subprocess.run(
            [sys.executable, '-B', str(SCRIPT), 'record-edit', '--edits', str(self.edits)],
            input=json.dumps(edit('2', level='draft_only')), capture_output=True, text=True,
            preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit)))
        self.assertEqual((result.returncode, result.stdout), (2, ''))
        self.assertEqual(self.edits.read_bytes(), before)
        self.assertEqual(self.record(edit('2', level='draft_only')).returncode, 0)

    def test_writers_at_the_same_time_lose_no_record(self):
        command = [sys.executable, str(SCRIPT), 'record-edit', '--edits', str(self.edits)]
        writers = [subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                   for _ in range(8)]
        for number, writer in enumerate(writers):
            writer.stdin.write(json.dumps(edit(str(number), level='draft_only')))
            writer.stdin.close()
        answers = []
        for writer in writers:
            with writer:
                answers.append(json.loads(writer.stdout.read()))
            self.assertEqual(writer.returncode, 0)
        rows = bot.parse_ledger(self.edits.read_text(), bot.edit_row)
        self.assertEqual({row['ticket_id'] for row in rows}, {str(n) for n in range(8)})
        # Each writer saw every row before its own, so the read and the write are one step.
        self.assertEqual(sorted(a['weeks'][0]['tickets'] for a in answers), list(range(1, 9)))

    def test_rollback_keeps_the_record_of_a_second_writer(self):
        self.record(edit('1', level='draft_only'))
        other = (json.dumps(edit('2')) + '\n').encode()
        limit = self.edits.stat().st_size + len(other) + 20
        with open(self.edits, 'ab', buffering=0) as second:
            fcntl.flock(second, fcntl.LOCK_EX)
            first = subprocess.Popen(
                [sys.executable, '-B', str(SCRIPT), 'record-edit', '--edits', str(self.edits)],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit)))
            self.addCleanup(first.kill)
            first.stdin.write(json.dumps(edit('3', level='draft_only')))
            first.stdin.flush()
            first.stdin.close()
            first.stdin = None
            with self.assertRaises(subprocess.TimeoutExpired, msg='record-edit did not wait for the lock'):
                first.wait(timeout=1)
            second.write(other)
        output, error = first.communicate(timeout=30)
        self.assertEqual((first.returncode, output), (2, ''))
        self.assertIn('cut short', error)
        rows = bot.parse_ledger(self.edits.read_text(), bot.edit_row)
        self.assertEqual([row['ticket_id'] for row in rows], ['1', '2'])

    def test_digest_refuses_a_missing_or_damaged_ledger(self):
        self.edits.write_text('')
        self.assertEqual((self.digest().returncode, self.digest().stdout), (2, ''))
        self.tickets.write_text('{"project": "project-b"}\n')
        result = self.digest()
        self.assertEqual((result.returncode, result.stdout), (2, ''))
        self.assertIn('ledger line 1', result.stderr)

    def test_line_push_log_never_stops_the_digest_or_leaks_a_line(self):
        self.edits.write_text('')
        self.tickets.write_text('')
        self.assertNotIn('LINE', self.digest().stdout)
        log = self.edits.with_name('push-count.jsonl')
        secret = 'someone@example.com'
        bad = ('{"to": "%s"}\n%s\n' % (secret, secret)).encode() + b'\xff\xfe\n'
        good = (push('2026-12-07', 2) + '\n' + push('2026-12-13', 3, to=secret) + '\n').encode()
        cases = [
            (None, None, 0, '無資料'),
            (b'', None, 0, '無資料'),
            (bad, None, 3, '無資料（另有 3 行紀錄無法讀取，未計入）'),
            (good, 5, 0, '5 則'),
            (bad + good, 5, 3, '5 則（另有 3 行紀錄無法讀取，未計入）'),
        ]
        for content, total, skipped, text in cases:
            if content is not None:
                log.write_bytes(content)
            result = self.digest('--line-push-log', str(log))
            self.assertEqual((result.returncode, result.stderr), (0, ''), content)
            answer = json.loads(result.stdout)
            self.assertEqual(answer['line_pushes'], {'total': total, 'skipped_lines': skipped})
            self.assertIn('- LINE 推播用量：%s\n' % text, answer['markdown'])
            self.assertNotIn(secret, result.stdout)
        folder = self.digest('--line-push-log', str(log.parent))
        self.assertEqual((folder.returncode, json.loads(folder.stdout)['line_pushes']['total']), (0, None))

    def test_close_loop_exit_codes(self):
        payload = dict(issue=dict(url=ISSUE % 9, state='closed', state_reason='completed', deployed=True),
                       ticket=dict(project='project-b', ticket_id='42', subject='影片', lang='tw', issue=ISSUE % 9),
                       send_action='support:send', send_actions=['support:send'])
        self.assertEqual(self.run_cli(payload, 'close-loop').returncode, 0)
        payload['issue']['deployed'] = False
        self.assertEqual(self.run_cli(payload, 'close-loop').returncode, 1)
        payload['send_actions'] = []
        result = self.run_cli(payload, 'close-loop')
        self.assertEqual((result.returncode, result.stdout), (2, ''))


if __name__ == '__main__':
    unittest.main()
