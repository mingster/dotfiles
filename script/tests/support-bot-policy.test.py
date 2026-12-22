"""#2629: the shared support bot policy, mostly its refusals."""
import importlib.util
import json
import subprocess
import sys
import unittest
from pathlib import Path

SCRIPT = Path(__file__).parent.parent / 'support-bot-policy.py'
spec = importlib.util.spec_from_file_location('support_bot_policy', SCRIPT)
bot = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bot)


def week(start, tickets=10, edited=0, severe_errors=0):
    return {'start': start, 'tickets': tickets, 'edited': edited, 'severe_errors': severe_errors}


class Promotion(unittest.TestCase):
    def promote(self, *weeks, current='draft_only', owner_go=True):
        return bot.promote(current, list(weeks), owner_go)

    def refused(self, reason, *weeks, **kw):
        result = self.promote(*weeks, **kw)
        self.assertFalse(result['allowed'])
        self.assertEqual(result['level'], kw.get('current', 'draft_only'))
        self.assertEqual(result['reasons'], [reason])

    def test_moves_up_one_level_at_the_exact_threshold(self):
        weeks = week('2026-11-30'), week('2026-12-07')
        self.assertEqual(self.promote(*weeks)['level'], 'auto_low_risk')
        self.assertEqual(self.promote(*weeks, current='auto_low_risk')['level'], 'full_auto')

    def test_refuses_edit_rate_of_ten_percent_or_more(self):
        self.refused('edit rate must be under 10% in each week', week('2026-11-30', edited=1), week('2026-12-07'))
        self.refused('edit rate must be under 10% in each week', week('2026-11-30'), week('2026-12-07', edited=5))
        self.assertTrue(self.promote(week('2026-11-30', 11, 1), week('2026-12-07', 11, 1))['allowed'])

    def test_refuses_under_twenty_tickets(self):
        self.refused('needs 20 tickets', week('2026-11-30', 10), week('2026-12-07', 9))

    def test_refuses_under_two_consecutive_weeks(self):
        self.refused('needs 2 consecutive weeks', week('2026-12-07', 40))
        self.refused('needs 2 consecutive weeks', week('2026-11-23', 40), week('2026-12-07', 40))
        self.refused('needs 2 consecutive weeks', week('2026-12-07', 40), week('2026-12-07', 40))

    def test_refuses_any_severe_error(self):
        self.refused('severe errors must be 0', week('2026-11-30', severe_errors=1), week('2026-12-07'))

    def test_refuses_without_a_real_owner_go(self):
        for go in (False, None, 'false', 1):
            self.refused('needs the owner go', week('2026-11-30'), week('2026-12-07'), owner_go=go)

    def test_old_good_weeks_do_not_hide_a_bad_recent_week(self):
        result = self.promote(week('2026-11-23', 50), week('2026-11-30', 50), week('2026-12-07', 50, 20))
        self.assertFalse(result['allowed'])

    def test_rejects_impossible_counts(self):
        for bad in (week('2026-12-07', 10, 11), week('2026-12-07', -1), week('2026-12-07', 10.5)):
            with self.assertRaises(ValueError):
                self.promote(week('2026-11-30'), bad)

    def test_one_severe_error_drops_every_level_to_draft_only(self):
        for current in bot.LEVELS:
            self.assertEqual(bot.demote(current, 1)['level'], 'draft_only')
            self.assertEqual(bot.demote(current, 0)['level'], current)


class Level(unittest.TestCase):
    def test_start_levels_and_category_override(self):
        self.assertEqual(bot.level('project-a', 'how_to')['level'], 'auto_low_risk')
        self.assertEqual(bot.level('project-b', 'how_to')['level'], 'draft_only')
        self.assertEqual(bot.level('unknown', 'how_to')['level'], 'draft_only')
        overrides = {'how_to': 'draft_only'}
        self.assertEqual(bot.level('project-a', 'how_to', overrides)['level'], 'draft_only')
        self.assertEqual(bot.level('project-a', 'setup', overrides)['level'], 'auto_low_risk')


class Route(unittest.TestCase):
    def route(self, **change):
        ticket = dict(level='full_auto', topic='how_to', risk='low', auto_turns=0, sentiment='neutral',
                      human_requested=False)
        return bot.route(**{**ticket, **change})

    def assert_route(self, priority, **change):
        result = self.route(**change)
        self.assertEqual((result['allowed'], result['priority']), (priority == 'L0', priority), change)

    def test_sends_low_risk_mail_on_both_auto_levels(self):
        self.assert_route('L0', level='auto_low_risk')
        self.assert_route('L0', level='full_auto', risk='high')
        self.assert_route('L0', auto_turns=1)

    def test_each_breaker_stops_auto_send_even_on_full_auto(self):
        for change in ({'level': 'draft_only'}, {'level': 'auto_low_risk', 'risk': 'high'}, {'auto_turns': 2},
                       {'auto_turns': 3}, {'sentiment': 'negative'}, {'human_requested': True},
                       {'topic': 'refund'}, {'topic': 'complaint'}):
            self.assert_route('L1', **change)

    def test_urgent_topics_are_urgent_and_never_auto_sent(self):
        for topic in ('billing', 'dispute', 'account_lock', 'security', 'incident'):
            self.assert_route('urgent', topic=topic)
            self.assert_route('urgent', topic=topic, human_requested=True)

    def test_rejects_unclear_signals(self):
        for change in ({'sentiment': 'unknown'}, {'risk': None}, {'auto_turns': '1'}, {'auto_turns': True},
                       {'human_requested': 'no'}, {'level': 'auto'}, {'topic': ''}):
            with self.assertRaises(ValueError, msg=change):
                self.route(**change)


class Classify(unittest.TestCase):
    def action(self, sender, subject='Hello', spam=False, official_domains=(), **headers):
        return bot.classify({'From': sender, 'Subject': subject, **headers}, spam, official_domains)['action']

    def test_official_notices_are_never_archived(self):
        noise = {'Auto-Submitted': 'auto-generated', 'Precedence': 'bulk', 'Return-Path': '<>'}
        # Spam flags and automatic headers never archive an official sender.
        automatic = {'Auto-Submitted': 'auto-generated', 'Return-Path': '<>'}
        for domain in ('apple.com', 'email.apple.com', 'google.com', 'accounts.google.com', 'paypal.com',
                       'payuni.com.tw', 'letsencrypt.org', 'godaddy.com', 'stripe.com'):
            sender = 'Notice <no-reply@%s>' % domain
            self.assertEqual(self.action(sender, 'Monthly report', spam=True, **automatic), 'L1', domain)
            self.assertEqual(self.action(sender, 'Your invoice is ready', spam=True, **noise), 'L1', domain)
            self.assertEqual(self.action(sender, 'Your account is suspended', spam=True, **noise), 'urgent', domain)
        self.assertEqual(self.action('no-reply@payuni.com.tw', '交易爭議通知', **noise), 'urgent')

    def test_official_account_lock_notice_is_urgent(self):
        for subject in ('Your account is locked', 'Account disabled', 'Your account has been restricted',
                        '您的帳號已被鎖定', '您的帳戶受到限制', 'アカウントがロックされました', 'アカウントが無効になりました'):
            self.assertEqual(self.action('alerts@paypal.com', subject, Precedence='bulk'), 'urgent', subject)

    def test_ssl_notice_from_an_unlisted_sender_reaches_a_human(self):
        headers = {'Precedence': 'bulk'}
        self.assertEqual(self.action('a@registrar.example', 'SSL certificate expires soon', **headers), 'L1')
        self.assertEqual(self.action('a@registrar.example', '您的網域即將到期', **headers), 'L1')

    def test_project_can_add_its_own_official_sender(self):
        headers = {'Precedence': 'bulk'}
        self.assertEqual(self.action('a@gateway.example', **headers), 'archive')
        self.assertEqual(
            self.action('a@gateway.example', 'Payout report', official_domains=['gateway.example'], **headers), 'L1')

    def test_archives_google_play_points_welcome(self):
        self.assertEqual(
            self.action('Google Play <googleplay-noreply@google.com>', '歡迎使用 Google Play Points'), 'archive')

    def test_archives_find_hub_opt_in(self):
        self.assertEqual(
            self.action('Google 的尋找中心 <noreply-findhub@google.com>', '加入 Google 尋找中心網路'), 'archive')

    def test_archives_consumer_and_marketing_senders(self):
        for sender in ('googlecommunityteam-noreply@google.com', 'googlealerts-noreply@google.com',
                       'store-marketing@google.com', 'newsletter@paypal.com', 'promotions@email.apple.com'):
            self.assertEqual(self.action(sender, 'News for you'), 'archive', sender)

    def test_archives_bulk_promo_from_an_official_domain(self):
        for header in ({'List-Unsubscribe': '<https://google.com/u>'}, {'List-ID': 'offers.google.com'},
                       {'Precedence': 'bulk'}):
            self.assertEqual(self.action('no-reply@google.com', 'Discover new features', **header), 'archive', header)

    def test_operational_subject_is_kept_despite_consumer_sender_or_bulk_headers(self):
        for subject in ('Verify your identity for Google Play Console', 'App Store Connect: your app status',
                        'Google Cloud: monthly notice', 'Google Workspace changes', 'Your billing summary',
                        'Invoice 1001', 'Your receipt from Apple', 'App Review result', 'Your app was approved',
                        'Search Console: new issue', 'Your domain settings', 'SSL certificate notice',
                        'Payout sent', 'Settlement report', '撥款通知', '您的電子發票', '商店審核結果', '身分驗證'):
            for sender in ('googleplay-noreply@google.com', 'no-reply@stripe.com'):
                self.assertEqual(
                    self.action(sender, subject, **{'List-Unsubscribe': '<mailto:u@a.example>'}), 'L1', subject)

    def test_urgent_notice_is_never_filtered(self):
        headers = {'List-Unsubscribe': '<mailto:u@a.example>', 'Precedence': 'bulk'}
        self.assertEqual(self.action('no-reply@accounts.google.com', 'Security alert', **headers), 'urgent')
        self.assertEqual(self.action('googleplay-noreply@google.com', '您的帳號已停用', **headers), 'urgent')
        self.assertEqual(self.action('no-reply@newebpay.com', '扣款失敗通知', **headers), 'urgent')

    def test_real_official_notices_reach_the_owner(self):
        for sender, subject in (
                ('googleplay-developer-noreply@google.com', 'Verify your identity to keep publishing'),
                ('no_reply@email.apple.com', 'App Store Connect: your submission is complete'),
                ('service@ecpay.com.tw', '特店審核通知'), ('service@newebpay.com', '信用卡服務核准通知'),
                ('receipts@stripe.com', 'Your receipt'), ('no-reply@payuni.com.tw', '撥款通知'),
                ('noreply@cloudflare.com', 'Your domain was added')):
            self.assertEqual(self.action(sender, subject), 'L1', sender)

    def test_archives_noise(self):
        self.assertEqual(self.action('a@b.example', **{'auto-submitted': 'auto-replied'}), 'archive')
        self.assertEqual(self.action('a@b.example', **{'PRECEDENCE': 'Bulk'}), 'archive')
        self.assertEqual(self.action('MAILER-DAEMON@b.example'), 'archive')
        self.assertEqual(self.action('a@b.example', spam=True), 'archive')

    def test_lookalike_domains_are_not_official(self):
        for domain in ('apple.com.evil.example', 'notapple.com', 'evil.example'):
            self.assertEqual(self.action('"no-reply@apple.com" <a@%s>' % domain, Precedence='bulk'), 'archive')

    def test_customer_mail_goes_on(self):
        self.assertEqual(self.action('Ann <ann@gmail.com>', **{'Auto-Submitted': 'no'}), 'customer')


class Disclose(unittest.TestCase):
    record = {'account': 'u1', 'email': 'ann@example.com'}

    def mail(self, sender, record=record, **kw):
        return bot.disclose('email', record, 'en', sender=sender, **kw)

    def test_allows_the_owner(self):
        self.assertEqual(self.mail(' Ann@Example.com '), {'allowed': True})
        self.assertEqual(bot.disclose('web', self.record, 'en', session_account='u1'), {'allowed': True})

    def test_refuses_any_other_address(self):
        for sender in ('bob@example.com', 'ann+1@example.com', 'ann@example.com.evil.example', '', None):
            self.assertFalse(self.mail(sender)['allowed'], sender)
        kelvin = {'account': 'u2', 'email': 'kim@example.com'}
        self.assertFalse(self.mail('Kim@example.com', kelvin)['allowed'])

    def test_refuses_when_the_reply_would_go_elsewhere(self):
        self.assertFalse(self.mail('ann@example.com', reply_to='bob@example.com')['allowed'])

    def test_refuses_web_ticket_without_the_owner_session(self):
        for session in (None, '', 'u2'):
            result = bot.disclose('web', self.record, 'en', session_account=session, sender='ann@example.com')
            self.assertFalse(result['allowed'])
        self.assertFalse(bot.disclose('web', {}, 'en', session_account=None)['allowed'])

    def test_refusal_is_the_same_for_a_mismatch_and_a_missing_account(self):
        for lang in ('tw', 'en', 'jp'):
            mismatch = bot.disclose('email', self.record, lang, sender='bob@example.com')
            missing = bot.disclose('email', None, lang, sender='bob@example.com')
            self.assertEqual(mismatch, missing)
            self.assertNotIn('ann', json.dumps(mismatch).lower().replace('cannot', ''))


class Time(unittest.TestCase):
    def test_quiet_hours_edges_in_taipei(self):
        for at, quiet in (('22:59', False), ('23:00', True), ('00:00', True), ('07:59', True), ('08:00', False)):
            self.assertEqual(bot.is_quiet('2026-12-16T%s:00+08:00' % at), quiet, at)
        self.assertTrue(bot.is_quiet('2026-12-16T15:00:00+00:00'))

    def test_sla_ignores_quiet_hours(self):
        for priority, minute in (('L0', 2), ('L1', 5), ('urgent', 2)):
            due = bot.sla(priority, '2026-12-16T02:00:00+08:00')['due_at'].isoformat()
            self.assertEqual(due, '2026-12-16T02:0%d:00+08:00' % minute)

    def reminder(self, opened, now, priority='L1', reminded=False):
        return bot.reminder(priority, opened + ':00+08:00', now + ':00+08:00', reminded)['allowed']

    def test_one_reminder_after_four_hours(self):
        self.assertFalse(self.reminder('2026-12-16T10:00', '2026-12-16T13:59'))
        self.assertTrue(self.reminder('2026-12-16T10:00', '2026-12-16T14:00'))
        self.assertFalse(self.reminder('2026-12-16T10:00', '2026-12-16T14:00', reminded=True))
        self.assertFalse(self.reminder('2026-12-16T10:00', '2026-12-16T14:00', priority='urgent'))

    def test_reminder_waits_for_the_morning(self):
        for opened in ('2026-12-16T19:00', '2026-12-16T22:00', '2026-12-17T01:00'):
            self.assertFalse(self.reminder(opened, '2026-12-17T07:59'), opened)
            self.assertTrue(self.reminder(opened, '2026-12-17T08:00'), opened)
        self.assertFalse(self.reminder('2026-12-16T10:00', '2026-12-16T23:00'))

    def test_rejects_a_time_without_an_offset(self):
        with self.assertRaises(ValueError):
            bot.is_quiet('2026-12-16T10:00:00')


class Incidents(unittest.TestCase):
    def group(self, *rows, **kw):
        reports = [{'id': 't%d' % i, 'project': p, 'topic': t, 'customer': c, 'at': '2026-12-16T%s:00+08:00' % at}
                   for i, (p, t, c, at) in enumerate(rows)]
        return bot.incidents(reports, **kw)['incidents']

    def test_two_customers_make_one_urgent_incident(self):
        found = self.group(('b', 'playback', 'c1', '10:00'), ('b', 'playback', 'c2', '11:00'),
                           ('b', 'playback', 'c3', '11:30'))
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]['report_ids'], ['t0', 't1', 't2'])
        self.assertEqual((found[0]['priority'], found[0]['escalate_to']), ('urgent', ['elon', 'ops']))
        self.assertEqual(sorted(found[0]['notice_draft']), ['en', 'jp', 'tw'])

    def test_unrelated_reports_are_not_grouped(self):
        first = ('b', 'playback', 'c1', '10:00')
        for second in (('b', 'playback', 'c1', '10:05'), ('b', 'login', 'c2', '10:05'),
                       ('a', 'playback', 'c2', '10:05'), ('b', 'playback', 'c2', '11:01')):
            self.assertEqual(self.group(first, second), [], second)
        self.assertEqual(self.group(first, ('b', 'playback', 'c2', '10:20'), window_minutes=15), [])


class Item(unittest.TestCase):
    summary = ['客戶詢問如何重設密碼。', '回覆說明重設步驟。']

    def item(self, lang='en', **change):
        fields = dict(project='project-b', ticket_id='42', subject='Reset', priority='L1', lang=lang,
                      draft='Open Settings.', send_action='support:send', send_actions=['support:send'],
                      summary=self.summary)
        return bot.item(**{**fields, **change})

    def test_summary_sits_above_the_draft(self):
        for lang in ('en', 'jp'):
            item = self.item(lang)
            self.assertEqual(item['body'], '客戶詢問如何重設密碼。\n回覆說明重設步驟。\n\nOpen Settings.')
            self.assertEqual(item['draft'], 'Open Settings.')
            self.assertEqual(item['buttons'], ['Send draft', 'Edit', 'Ignore'])

    def test_tw_draft_needs_no_summary(self):
        self.assertEqual(self.item('tw', draft='請開啟設定。', summary=None)['body'], '請開啟設定。')

    def test_rejects_a_missing_or_wrong_summary(self):
        ask, reply = self.summary
        for bad in (None, [], [ask], [ask, ''], [ask, reply, ask], 'ab', [ask, 'Explains the steps.'],
                    [ask, '手順を説明します。'], [ask, '这是回复说明。'], [ask, reply + '\n' + reply]):
            for lang in ('en', 'jp'):
                with self.assertRaises(ValueError, msg=bad):
                    self.item(lang, summary=bad)

    def test_rejects_an_item_that_cannot_send(self):
        for change in ({'send_action': ''}, {'send_action': None}, {'send_action': 'noop'}, {'send_actions': []},
                       {'send_action': 'send', 'send_actions': 'support:send'}, {'draft': ' '}, {'priority': 'L0'}):
            with self.assertRaises(ValueError, msg=change):
                self.item(**change)


class Cli(unittest.TestCase):
    def run_cli(self, command, payload):
        text = payload if isinstance(payload, str) else json.dumps(payload)
        return subprocess.run([sys.executable, str(SCRIPT), command], input=text, capture_output=True, text=True)

    def test_exit_codes(self):
        ticket = dict(level='full_auto', topic='how_to', risk='low', auto_turns=0, sentiment='neutral',
                      human_requested=False)
        sent = self.run_cli('route', ticket)
        self.assertEqual((sent.returncode, json.loads(sent.stdout)['priority']), (0, 'L0'))
        self.assertEqual(self.run_cli('route', {**ticket, 'auto_turns': 2}).returncode, 1)

    def test_bad_input_exits_2_with_no_answer(self):
        for command, payload in (('route', {}), ('route', 'not json'), ('route', []), ('nope', {}),
                                 ('incidents', {'reports': [{}]}), ('classify', {'headers': None})):
            result = self.run_cli(command, payload)
            self.assertEqual((result.returncode, result.stdout), (2, ''), (command, payload))

    def test_times_print_as_iso(self):
        result = self.run_cli('sla', {'priority': 'L1', 'received_at': '2026-12-16T00:00:00+00:00'})
        self.assertEqual(json.loads(result.stdout), {'due_at': '2026-12-16T08:05:00+08:00'})


if __name__ == '__main__':
    unittest.main()
