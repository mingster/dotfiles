#!/usr/bin/env python3
"""Shared support bot policy: pure decisions, no network, no files, no dependencies (#2629).

  support-bot-policy.py <command> < input.json

Each command reads one JSON object on stdin (the keyword arguments of the function with the same name) and
prints one JSON object. Exit 0: allowed or answered. Exit 1: refused ("allowed": false). Exit 2: bad input,
which an adapter treats as refused. Rules and examples: docs/agents/support-bot-core.md.

Commands: level, promote, demote, route, classify, disclose, sla, reminder, incidents, item
"""
from __future__ import annotations

import inspect
import json
import re
import sys
from datetime import datetime, timedelta, timezone
from email.utils import parseaddr

LEVELS = ('draft_only', 'auto_low_risk', 'full_auto')
# This repo is public, so projects go by alias. An unlisted project starts at draft_only.
START_LEVEL = {'project-a': 'auto_low_risk', 'project-b': 'draft_only'}

PROMOTE_WEEKS = 2
PROMOTE_MIN_TICKETS = 20
MAX_AUTO_TURNS = 2

URGENT_TOPICS = ('billing', 'dispute', 'account_lock', 'security', 'incident')
L1_TOPICS = ('refund', 'complaint')
SENTIMENTS = ('positive', 'neutral', 'negative')
RISKS = ('low', 'high')

# Taiwan has no daylight saving time, so a fixed offset is exact and needs no tz database.
TAIPEI = timezone(timedelta(hours=8))
QUIET_START, QUIET_END = 23, 8
SLA = {'L0': timedelta(minutes=2), 'L1': timedelta(minutes=5), 'urgent': timedelta(minutes=2)}
REMINDER_AFTER = timedelta(hours=4)
INCIDENT_MIN_REPORTERS = 2

OFFICIAL_DOMAINS = (
    'apple.com', 'google.com', 'paypal.com', 'payuni.com.tw',
    'stripe.com', 'ecpay.com.tw', 'newebpay.com',
    'cloudflare.com', 'godaddy.com', 'namecheap.com', 'gandi.net',
    'letsencrypt.org', 'digicert.com', 'sectigo.com', 'zerossl.com',
)
URGENT_NOTICE = re.compile(
    r'dispute|chargeback|suspen|terminat|expir|security|unauthori[sz]ed|fraud|action required|fail'
    r'|locked|lockout|disabled|deactivat|restrict'
    r'|爭議|拒付|停用|停權|終止|到期|過期|安全|盜刷|失敗|鎖定|封鎖|凍結|受限|限制'
    r'|異議|停止|期限|不正|セキュリティ|ロック|無効|制限',
    re.I,
)
DOMAIN_OR_SSL = re.compile(r'\b(?:ssl|tls|domain|certificate)\b|網域|憑證|ドメイン|証明書', re.I)
LAPSE = re.compile(r'expir|renew|suspen|revo[ck]|到期|過期|續約|續期|停用|撤銷|期限|更新|失効', re.I)

# Official domains also send consumer promos (#2839). These are archived unless the subject is urgent or
# matches OPERATIONAL, which covers developer, billing and account work the owner has to see.
CONSUMER_SENDERS = (
    'googleplay-noreply@google.com', 'noreply-findhub@google.com',
    'googlecommunityteam-noreply@google.com', 'googlealerts-noreply@google.com',
)
MARKETING_LOCAL = re.compile(r'(?:.*[-_.])?(?:marketing|newsletters?|promotions?)')
OPERATIONAL = re.compile(
    r'console|app store connect|developer|\bcloud\b|workspace|\bapi\b|policy'
    r'|billing|invoice|receipt|payment|payout|settlement|refund|transaction|\borders?\b'
    r'|verif|review|approv|reject|\b(?:ssl|tls|dns|domain|certificate)\b'
    r'|開發人員|開發者|政策|帳單|發票|收據|付款|扣款|款項|撥款|請款|結算|對帳|退款|交易|訂單'
    r'|驗證|認證|審查|審核|核准|網域|憑證'
    r'|請求|領収|支払|審査|承認|認証|ドメイン|証明書',
    re.I,
)

BUTTONS = ('Send draft', 'Edit', 'Ignore')
LANGS = ('tw', 'en', 'jp')
HAN = re.compile(r'[一-鿿]')
KANA = re.compile(r'[぀-ヿ]')

# The same words whether the record is missing or belongs to someone else, so a reply never confirms an account.
NO_MATCH_REPLY = {
    'tw': '為了保護帳號安全，我們無法在這裡提供帳號或訂單資訊。請登入後從網站送出客服單，或使用您註冊的電子郵件與我們聯絡。',
    'en': 'To keep accounts safe, we cannot share account or order details here. '
          'Please sign in and open a support ticket on our site, or write to us from the email address you registered with.',
    'jp': 'アカウント保護のため、こちらではアカウントやご注文の情報をご案内できません。'
          'ログインのうえサイトからお問い合わせいただくか、ご登録のメールアドレスからご連絡ください。',
}
OUTAGE_NOTICE = {
    'tw': '我們收到多位用戶回報服務異常，目前正在調查。有進一步消息會立即通知您，造成不便，敬請見諒。',
    'en': 'Several customers have reported a problem with our service, and we are looking into it now. '
          'We will update you as soon as we know more. We are sorry for the trouble.',
    'jp': '複数のお客様からサービスの不具合についてご報告をいただき、現在調査しております。'
          '詳細が分かり次第ご案内いたします。ご不便をおかけし申し訳ございません。',
}


def _one_of(name, value, allowed):
    if value not in allowed:
        raise ValueError('%s must be one of %s, got %r' % (name, ', '.join(allowed), value))
    return value


def _count(name, value):
    if type(value) is not int or value < 0:
        raise ValueError('%s must be a whole number of 0 or more, got %r' % (name, value))
    return value


def _when(value):
    moment = datetime.fromisoformat(value) if isinstance(value, str) else value
    if not isinstance(moment, datetime) or moment.tzinfo is None:
        raise ValueError('time needs a UTC offset, got %r' % (value,))
    return moment.astimezone(TAIPEI)


def _text(name, value):
    if not isinstance(value, str) or not value.strip():
        raise ValueError('%s is missing' % name)
    return value.strip()


# Autonomy

def level(project, category, overrides=None):
    """The autonomy level of one ticket category. overrides maps a category to the level it was moved to."""
    value = (overrides or {}).get(category, START_LEVEL.get(project, 'draft_only'))
    return {'level': _one_of('level', value, LEVELS)}


def promote(current, weeks, owner_go):
    """One step up, only on the last two weeks of evidence and the owner's go.

    weeks: [{"start": "2026-12-07", "tickets": 12, "edited": 1, "severe_errors": 0}, ...], one category.
    """
    _one_of('current', current, LEVELS)
    parsed = sorted(
        ((datetime.fromisoformat(w['start']).date(), _count('tickets', w['tickets']),
          _count('edited', w['edited']), _count('severe_errors', w['severe_errors'])) for w in weeks),
    )[-PROMOTE_WEEKS:]
    if any(edited > tickets for _, tickets, edited, _ in parsed):
        raise ValueError('edited is larger than tickets')
    reasons = []
    starts = [row[0] for row in parsed]
    if len(parsed) < PROMOTE_WEEKS or any(b - a != timedelta(days=7) for a, b in zip(starts, starts[1:])):
        reasons.append('needs 2 consecutive weeks')
    if sum(row[1] for row in parsed) < PROMOTE_MIN_TICKETS:
        reasons.append('needs 20 tickets')
    if any(tickets and edited * 10 >= tickets for _, tickets, edited, _ in parsed):
        reasons.append('edit rate must be under 10% in each week')
    if any(row[3] for row in parsed):
        reasons.append('severe errors must be 0')
    if owner_go is not True:
        reasons.append('needs the owner go')
    if current == LEVELS[-1]:
        reasons.append('already at full_auto')
    new = current if reasons else LEVELS[LEVELS.index(current) + 1]
    return {'allowed': not reasons, 'level': new, 'reasons': reasons}


def demote(current, severe_errors):
    """One severe error drops the category to draft_only at once."""
    _one_of('current', current, LEVELS)
    return {'level': 'draft_only' if _count('severe_errors', severe_errors) else current}


def route(level, topic, risk, auto_turns, sentiment, human_requested):
    """Where a customer message goes: L0 (send now), L1 (Orca Item) or urgent. Only L0 is allowed to auto send."""
    _one_of('level', level, LEVELS)
    _one_of('risk', risk, RISKS)
    _one_of('sentiment', sentiment, SENTIMENTS)
    _text('topic', topic)
    if type(human_requested) is not bool:
        raise ValueError('human_requested must be true or false')
    reasons = []
    if topic in URGENT_TOPICS:
        reasons.append('urgent topic: %s' % topic)
    if human_requested:
        reasons.append('customer asked for a human')
    if topic in L1_TOPICS:
        reasons.append('sensitive topic: %s' % topic)
    if sentiment == 'negative':
        reasons.append('negative sentiment')
    if _count('auto_turns', auto_turns) >= MAX_AUTO_TURNS:
        reasons.append('2 auto replies already sent in a row')
    if level == 'draft_only':
        reasons.append('level is draft_only')
    if level == 'auto_low_risk' and risk != 'low':
        reasons.append('not low risk')
    priority = 'urgent' if topic in URGENT_TOPICS else 'L1' if reasons else 'L0'
    return {'allowed': not reasons, 'priority': priority, 'reasons': reasons}


# Inbound mail

def classify(headers, spam=False, official_domains=()):
    """Sort one inbound mail: archive (count only), L1, urgent, or customer (go on to route).

    An official sender is checked first. An urgent subject is never filtered; a consumer or bulk mail with no
    operational subject is archived. official_domains adds the project's own registrar and payment gateway.
    A forged sender still only reaches a human, never a reply.
    """
    head = {str(k).lower(): str(v).strip() for k, v in headers.items()}
    address = parseaddr(head.get('from', ''))[1].lower()
    local, _, domain = address.rpartition('@')
    subject = head.get('subject', '')
    known = OFFICIAL_DOMAINS + tuple(d.lower() for d in official_domains)
    if any(domain == d or domain.endswith('.' + d) for d in known):
        promo = None
        if address in CONSUMER_SENDERS or MARKETING_LOCAL.fullmatch(local):
            promo = 'consumer or marketing sender'
        elif head.get('list-unsubscribe') or head.get('list-id') or head.get('precedence', '').lower() == 'bulk':
            promo = 'bulk mail'
        if URGENT_NOTICE.search(subject):
            action = 'urgent'
        elif promo and not OPERATIONAL.search(subject):
            return {'action': 'archive', 'reason': '%s on an official domain: %s' % (promo, domain)}
        else:
            action = 'L1'
        return {'action': action, 'reason': 'official sender: %s' % domain}

    noise = None
    if head.get('auto-submitted', 'no').lower() != 'no':
        noise = 'Auto-Submitted'
    elif head.get('precedence', '').lower() == 'bulk':
        noise = 'Precedence: bulk'
    elif local == 'mailer-daemon' or head.get('return-path') == '<>':
        noise = 'mailer-daemon'
    elif spam is not False:
        noise = 'spam'
    if noise and DOMAIN_OR_SSL.search(subject) and LAPSE.search(subject):
        return {'action': 'L1', 'reason': 'domain or SSL notice from an unlisted sender, check that it is real'}
    if noise:
        return {'action': 'archive', 'reason': noise}
    return {'action': 'customer', 'reason': 'customer mail'}


# Personal data

def _address(value):
    # Only ASCII is lowered: some non ASCII letters lower to ASCII ones and would match another account.
    value = (value or '').strip()
    return value.lower() if value.isascii() else value


def disclose(channel, record, lang, session_account=None, sender=None, reply_to=None):
    """May the reply hold details of this record ({"account": ..., "email": ...}, or null when not found)?"""
    _one_of('channel', channel, ('web', 'email'))
    _one_of('lang', lang, LANGS)
    record = record or {}
    if channel == 'web':
        allowed = bool(session_account) and session_account == record.get('account')
    else:
        owner = _address(record.get('email'))
        # The answer goes to Reply-To when there is one, so it has to be the owner's address too.
        allowed = bool(owner) and _address(sender) == owner and _address(reply_to or sender) == owner
    if allowed:
        return {'allowed': True}
    return {'allowed': False, 'reply': NO_MATCH_REPLY[lang]}


# Time

def is_quiet(now):
    hour = _when(now).hour
    return hour >= QUIET_START or hour < QUIET_END


def sla(priority, received_at):
    """When the first action is due. Quiet hours hold back only the L1 reminder, never these."""
    _one_of('priority', priority, SLA)
    return {'due_at': _when(received_at) + SLA[priority]}


def reminder(priority, opened_at, now, reminded):
    """Is the single L1 reminder due now? Four hours after opening, moved to 08:00 when that is in quiet hours."""
    _one_of('priority', priority, SLA)
    now, due = _when(now), _when(opened_at) + REMINDER_AFTER
    if is_quiet(due):
        day = due + timedelta(days=1) if due.hour >= QUIET_START else due
        due = day.replace(hour=QUIET_END, minute=0, second=0, microsecond=0)
    allowed = priority == 'L1' and reminded is False and now >= due and not is_quiet(now)
    return {'allowed': allowed, 'due_at': due}


# Incidents

def incidents(reports, window_minutes=60):
    """Group reports of one project and topic. Two customers within the window make one urgent incident.

    reports: [{"id": "t1", "project": "project-b", "topic": "playback", "customer": "c1", "at": "<ISO time>"}, ...]
    """
    if not _count('window_minutes', window_minutes):
        raise ValueError('window_minutes must be above 0')
    window = timedelta(minutes=window_minutes)
    groups = {}
    for at, report in sorted(((_when(r['at']), r) for r in reports), key=lambda pair: pair[0]):
        runs = groups.setdefault((_text('project', report['project']), _text('topic', report['topic'])), [])
        if not runs or at - runs[-1][-1][0] > window:
            runs.append([])
        runs[-1].append((at, report))
    found = []
    for (project, topic), runs in groups.items():
        for run in runs:
            if len({_text('customer', report['customer']) for _, report in run}) < INCIDENT_MIN_REPORTERS:
                continue
            found.append({
                'project': project, 'topic': topic, 'priority': 'urgent', 'escalate_to': ['elon', 'ops'],
                'report_ids': [report['id'] for _, report in run],
                'first_at': run[0][0], 'last_at': run[-1][0], 'notice_draft': dict(OUTAGE_NOTICE),
            })
    return {'incidents': found}


# Orca Item

def _is_simplified(char):
    """In the mainland character set but not in the Taiwan one."""
    try:
        char.encode('cp950')
        return False
    except UnicodeEncodeError:
        pass
    try:
        char.encode('gb2312')
        return True
    except UnicodeEncodeError:
        return False


def _summary_lines(summary):
    lines = summary if isinstance(summary, list) else []
    if len(lines) != 2 or not all(isinstance(line, str) and line.strip() for line in lines):
        raise ValueError('a draft that is not tw needs a 2 line summary: what the customer asks, what the reply says')
    for line in lines:
        if len(line.strip().splitlines()) != 1 or not HAN.search(line) or KANA.search(line) \
                or any(_is_simplified(c) for c in HAN.findall(line)):
            raise ValueError('each summary line must be one line of Traditional Chinese')
    return [line.strip() for line in lines]


def item(project, ticket_id, subject, priority, lang, draft, send_action, send_actions, summary=None):
    """The `Needs you` Item. body is for the owner, draft is the only text that may go to the customer.

    send_actions lists the send calls the adapter has registered. Any other send_action is refused, so no Item
    is a dead end.
    """
    _one_of('priority', priority, ('L1', 'urgent'))
    _one_of('lang', lang, LANGS)
    if not isinstance(send_actions, (list, tuple)):
        raise ValueError('send_actions must be a list')
    _one_of('send_action', _text('send_action', send_action), send_actions)
    body = draft = _text('draft', draft)
    if lang != 'tw':
        body = '\n'.join(_summary_lines(summary)) + '\n\n' + body
    title = '[%s] %s %s: %s' % (
        priority, _text('project', project), _text('ticket_id', ticket_id), ' '.join(_text('subject', subject).split()))
    return {'title': title, 'body': body, 'draft': draft, 'buttons': list(BUTTONS), 'send_action': send_action}


COMMANDS = {f.__name__: f for f in (level, promote, demote, route, classify, disclose, sla, reminder, incidents, item)}


def main(argv):
    if argv in (['-h'], ['--help']):
        print(__doc__.strip())
        return 0
    if len(argv) != 1 or argv[0] not in COMMANDS:
        print('usage: support-bot-policy.py {%s} < input.json' % ','.join(COMMANDS), file=sys.stderr)
        return 2
    command = COMMANDS[argv[0]]
    try:
        payload = json.load(sys.stdin)
        if not isinstance(payload, dict):
            raise ValueError('input must be a JSON object')
        inspect.signature(command).bind(**payload)
        result = command(**payload)
    except KeyError as error:
        print('support-bot-policy: missing field %s' % error, file=sys.stderr)
        return 2
    except (ValueError, TypeError, AttributeError) as error:
        print('support-bot-policy: %s' % error, file=sys.stderr)
        return 2
    print(json.dumps(result, ensure_ascii=False, default=datetime.isoformat))
    return 0 if result.get('allowed', True) else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
