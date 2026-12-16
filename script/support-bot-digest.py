#!/usr/bin/env python3
"""Support bot weekly digest, owner edit ledger and bug fixed notice (#2630). No network, no dependencies.

  support-bot-digest.py record-edit --edits <edits.jsonl> < input.json
  support-bot-digest.py digest --tickets <tickets.jsonl> --edits <edits.jsonl>
                        [--line-push-log <push-count.jsonl>] < input.json
  support-bot-digest.py close-loop < input.json

Each command reads one JSON object on stdin and prints one JSON object. Only record-edit writes, one line to the
--edits file. Exit 0: answered. Exit 1: refused ("allowed": false). Exit 2: bad input or a bad ledger line, with
nothing printed on stdout. --line-push-log adds the LINE pushes of the digest week. Its lines look like
{"date": "2026-12-09", "channel": "line", "count": 1}. A missing log or a bad line there never stops the digest.
Every promotion, demotion and Item rule comes from support-bot-policy.py.
Fields and examples: docs/agents/support-bot-core.md.
"""
from __future__ import annotations

import argparse
import fcntl
import importlib.util
import json
import os
import re
import sys
from datetime import date, datetime, timedelta
from pathlib import Path

_spec = importlib.util.spec_from_file_location('support_bot_policy', Path(__file__).with_name('support-bot-policy.py'))
policy = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(policy)

WEEK = timedelta(days=7)
TOP_PAIN_POINTS = 5
MAX_PROPOSALS = 5
EXCERPT = 200
OUTCOMES = {
    'auto_resolved': 'L0 自動回覆',
    'owner_approved': 'L1 核准後寄出',
    'unanswered': 'L1 尚未寄出或已忽略',
    'urgent': '緊急與事故',
    'archived': '靜默封存的雜訊',
}
DAY = re.compile(r'\d{4}-\d{2}-\d{2}', re.ASCII)
ISSUE_URL = re.compile(r'https://github\.com/[\w.-]+/[\w.-]+/issues/([1-9]\d*)', re.ASCII)
REASONS_TW = {
    'needs 2 consecutive weeks': '需要連續 2 週都有草稿紀錄',
    'needs 20 tickets': '2 週合計未滿 20 件',
    'edit rate must be under 10% in each week': '每週修改率都要低於 10%',
    'severe errors must be 0': '有嚴重錯誤',
    'already at full_auto': '已是最高等級',
}
FIXED_NOTICE = {
    'tw': '您好，我是 AI 客服助理。您先前回報的「{subject}」問題已經修復並上線。\n\n'
          '請重新整理頁面或更新到最新版本後再試一次。如果問題仍然存在，直接回覆這封訊息，我們會繼續協助您。',
    'en': 'Hello, this is the AI support assistant. The problem you reported, "{subject}", is now fixed and live.\n\n'
          'Please refresh the page or update to the latest version, then try again. '
          'If it still happens, reply to this message and we will keep helping you.',
    'jp': 'AIサポートアシスタントです。ご報告いただいた「{subject}」の問題は修正され、現在ご利用いただけます。\n\n'
          'ページを再読み込みするか、最新バージョンに更新してから、もう一度お試しください。'
          '解決しない場合は、このメッセージにご返信ください。引き続きサポートいたします。',
}


# Ledger rows

def _issue(value):
    if not isinstance(value, str) or not ISSUE_URL.fullmatch(value):
        raise ValueError('issue must be a GitHub issue URL, got %r' % (value,))
    return value


def edit_row(project, category, ticket_id, bot_draft, final_sent, severe_error, timestamp, changed=None):
    """One draft the owner sent. changed is always worked out here; a stored value that disagrees is refused."""
    if type(severe_error) is not bool:
        raise ValueError('severe_error must be true or false')
    differs = policy._text('bot_draft', bot_draft) != policy._text('final_sent', final_sent)
    if changed is not None and changed is not differs:
        raise ValueError('changed does not match bot_draft and final_sent')
    return {
        'timestamp': policy._when(timestamp), 'project': policy._text('project', project),
        'category': policy._text('category', category), 'ticket_id': policy._text('ticket_id', ticket_id),
        'bot_draft': bot_draft, 'final_sent': final_sent, 'changed': differs, 'severe_error': severe_error,
    }


def ticket_row(project, ticket_id, outcome, timestamp, category=None, topic=None, issue=None):
    """The state of one ticket. A later row for the same ticket replaces it. Archived noise needs no labels."""
    policy._one_of('outcome', outcome, tuple(OUTCOMES))
    if outcome != 'archived':
        category, topic = policy._text('category', category), policy._text('topic', topic)
    return {
        'timestamp': policy._when(timestamp), 'project': policy._text('project', project),
        'ticket_id': policy._text('ticket_id', ticket_id), 'outcome': outcome,
        'category': category, 'topic': topic, 'issue': None if issue is None else _issue(issue),
    }


def parse_ledger(text, make_row):
    """Every line must be valid. Skipping a bad one could hide a severe error, so it stops the run instead."""
    rows = []
    # Not splitlines(): it also splits on characters such as U+2028, which are legal inside a JSON string.
    lines = text.split('\n')
    if lines[-1] == '':
        lines.pop()
    for number, line in enumerate(lines, 1):
        try:
            row = json.loads(line)
            if not isinstance(row, dict):
                raise ValueError('not a JSON object')
            rows.append(make_row(**row))
        except (ValueError, TypeError) as error:
            raise ValueError('ledger line %d: %s' % (number, error)) from None
    return rows


# Edit rate

def week_start(moment):
    """The Monday, in Taipei, of the week that holds this time."""
    day = policy._when(moment).date()
    return day - timedelta(days=day.weekday())


def category_weeks(edits, project, category, last_week):
    """The last 2 weeks of one category, in the shape policy.promote takes.

    A ticket counts once, in the week of its latest draft, and as edited when any of its drafts was. So a retried
    record never lowers the edit rate. A week without drafts is left out, because it proves nothing.
    """
    tickets = {}
    for row in sorted(edits, key=lambda row: row['timestamp']):
        week = week_start(row['timestamp'])
        if (row['project'], row['category']) != (project, category) or not last_week - WEEK <= week <= last_week:
            continue
        seen = tickets.setdefault(row['ticket_id'], {'edited': False, 'severe': False})
        seen['week'] = week
        seen['edited'] |= row['changed']
        seen['severe'] |= row['severe_error']
    weeks = []
    for start in (last_week - WEEK, last_week):
        found = [t for t in tickets.values() if t['week'] == start]
        if found:
            weeks.append({'start': start.isoformat(), 'tickets': len(found),
                          'edited': sum(t['edited'] for t in found), 'severe_errors': sum(t['severe'] for t in found)})
    return weeks


def category_status(edits, project, category, last_week, overrides):
    """Level and promotion evidence. This never promotes: ready means only the owner's go is missing."""
    weeks = category_weeks(edits, project, category, last_week)
    # A severe error after the digest week counts too, so a late digest never offers a promotion over it.
    severe = len({r['ticket_id'] for r in edits if (r['project'], r['category']) == (project, category)
                  and r['severe_error'] and week_start(r['timestamp']) >= last_week - WEEK})
    level = policy.demote(policy.level(project, category, overrides)['level'], severe)['level']
    reasons = policy.promote(level, weeks, True)['reasons']
    if severe and 'severe errors must be 0' not in reasons:
        reasons.append('severe errors must be 0')
    return {'category': category, 'level': level, 'weeks': weeks, 'severe_errors': severe,
            'ready': not reasons, 'reasons': reasons}


def record_edit(edits, row, level):
    """What to do after a new row: the level to use from now on, and the weeks to pass to policy.promote."""
    return {
        'record': row,
        'level': policy.demote(level, int(row['severe_error']))['level'],
        'weeks': category_weeks(edits + [row], row['project'], row['category'], week_start(row['timestamp'])),
    }


# Digest

def _latest(rows):
    """One row per ticket, the newest. On the same time the later line wins."""
    return {row['ticket_id']: row for row in sorted(rows, key=lambda row: row['timestamp'])}


def _line(text):
    """Ledger text on one line with Markdown escaped, so it cannot add rows, links or numbered proposals."""
    return re.sub(r'([\\`*\[\]<>|])', r'\\\1', ' '.join(text.split()))


def _excerpt(text):
    text = ' '.join(text.split())
    return _line(text if len(text) <= EXCERPT else text[:EXCERPT] + '…')


def _rate(part, whole):
    return '%d/%d (%.1f%%)' % (part, whole, 100 * part / whole) if whole else '無資料'


def pain_points(tickets, open_issues):
    groups = {}
    for row in tickets:
        if row['outcome'] != 'archived':
            groups.setdefault((row['category'], row['topic']), []).append(row)
    ranked = sorted(groups.items(), key=lambda pair: (-len(pair[1]), pair[0]))[:TOP_PAIN_POINTS]
    return [{'category': category, 'topic': topic, 'tickets': len(rows),
             'open_issues': sorted({r['issue'] for r in rows if r['issue'] in open_issues})}
            for (category, topic), rows in ranked]


def proposals(edits, topics):
    """At most 5, one per topic, the most edited topics first. edits: this week's rows of one project."""
    groups = {}
    for row in _latest([row for row in edits if row['changed']]).values():
        groups.setdefault((row['category'], topics.get(row['ticket_id']) or row['category']), []).append(row)
    ranked = sorted(groups.items(), key=lambda pair: (-len(pair[1]), pair[0]))[:MAX_PROPOSALS]
    found = []
    for number, ((category, topic), rows) in enumerate(ranked, 1):
        newest = max(rows, key=lambda row: row['timestamp'])
        # A sensitive topic is a rule for handling, not an answer to publish.
        sensitive = {category, topic} & {*policy.URGENT_TOPICS, *policy.L1_TOPICS}
        internal = sensitive or any(row['severe_error'] for row in rows)
        found.append({
            'number': number, 'target': 'Playbook' if internal else 'FAQ', 'category': category, 'topic': topic,
            'edited_tickets': len(rows), 'ticket_id': newest['ticket_id'],
            'bot_draft': newest['bot_draft'], 'final_sent': newest['final_sent'],
        })
    return found


def _push_row(line):
    row = json.loads(line)
    day, channel, count = row['date'], row['channel'], row['count']
    # The pattern first: newer Python versions also take other ISO forms, such as 20261209.
    if not DAY.fullmatch(day) or not isinstance(channel, str) or type(count) is not int or count < 1:
        raise ValueError('not a push count')
    return date.fromisoformat(day), channel, count


def line_pushes(log, monday):
    """LINE pushes from Monday to Sunday. log: the bytes of a push count log, empty when it could not be read.

    Unlike the ledgers, a bad line is counted and left out: it can only make this total too low, never hide an error.
    total is None when no line could be read, because that does not prove there were 0 pushes.
    """
    rows, skipped = [], 0
    for line in log.split(b'\n'):
        if line.strip():
            try:
                rows.append(_push_row(line))
            except (ValueError, TypeError, KeyError, RecursionError):
                skipped += 1
    total = sum(count for day, channel, count in rows if channel == 'line' and monday <= day < monday + WEEK)
    return {'total': total if rows else None, 'skipped_lines': skipped}


def digest(tickets, edits, project, week, open_issues, overrides=None, line_push_log=None):
    """The weekly digest of one project. week is the Monday it starts on, in Taipei time.

    line_push_log: see line_pushes. None leaves LINE pushes out of the digest.
    """
    policy._text('project', project)
    monday = date.fromisoformat(week)
    if monday.weekday() != 0:
        raise ValueError('week must be a Monday, got %s' % week)
    if not isinstance(open_issues, list):
        raise ValueError('open_issues must be a list')
    open_issues = {_issue(url) for url in open_issues}

    tickets = [row for row in tickets if row['project'] == project]
    edits = [row for row in edits if row['project'] == project]
    this_week = list(_latest([r for r in tickets if week_start(r['timestamp']) == monday]).values())
    week_edits = [r for r in edits if week_start(r['timestamp']) == monday]

    volume = {outcome: sum(r['outcome'] == outcome for r in this_week) for outcome in OUTCOMES}
    answerable = len(this_week) - volume['archived']
    names = {r['category'] for r in this_week if r['outcome'] != 'archived'}
    names |= {r['category'] for r in edits if week_start(r['timestamp']) >= monday - WEEK}
    result = {
        'project': project, 'week': week, 'total': len(this_week), 'volume': volume,
        'auto_resolution': {'resolved': volume['auto_resolved'], 'of': answerable},
        'categories': [category_status(edits, project, name, monday, overrides) for name in sorted(names)],
        'pain_points': pain_points(this_week, open_issues),
        'proposals': proposals(week_edits, {key: row['topic'] for key, row in _latest(tickets).items()}),
    }
    if line_push_log is not None:
        result['line_pushes'] = line_pushes(line_push_log, monday)
    return {**result, 'markdown': render(result)}


def _verdict(status):
    if status['ready']:
        return '已達升級門檻，等您同意'
    text = '未達門檻：' + '、'.join(REASONS_TW.get(reason, reason) for reason in status['reasons'])
    return text + '（已降為 draft_only）' if status['severe_errors'] else text


def _push_lines(pushes):
    total = '無資料' if pushes['total'] is None else '%d 則' % pushes['total']
    skipped = '（另有 %d 行紀錄無法讀取，未計入）' % pushes['skipped_lines'] if pushes['skipped_lines'] else ''
    return ['- LINE 推播用量：%s%s' % (total, skipped)]


def render(result):
    monday = date.fromisoformat(result['week'])
    auto = result['auto_resolution']
    out = [
        '# %s 客服週報（%s 至 %s）' % (_line(result['project']), monday, monday + timedelta(days=6)), '',
        '## 處理量', '', '- 總件數：%d' % result['total'],
        *('- %s：%d' % (label, result['volume'][outcome]) for outcome, label in OUTCOMES.items()),
        '- 自動解決率（不含雜訊）：%s' % _rate(auto['resolved'], auto['of']),
        *(_push_lines(result['line_pushes']) if 'line_pushes' in result else []), '',
        '## 各類別修改率', '',
        '升級門檻：連續 2 週、合計 20 件以上、每週修改率低於 10%、嚴重錯誤 0 件，並經您同意。', '',
    ]
    if result['categories']:
        out += ['| 類別 | 等級 | 前一週修改率 | 本週修改率 | 嚴重錯誤 | 升級判斷 |', '|---|---|---|---|---|---|']
    for status in result['categories']:
        rates = {w['start']: _rate(w['edited'], w['tickets']) for w in status['weeks']}
        out.append('| %s | %s | %s | %s | %d | %s |' % (
            _line(status['category']), status['level'], rates.get((monday - WEEK).isoformat(), '無資料'),
            rates.get(monday.isoformat(), '無資料'), status['severe_errors'], _verdict(status)))
    if not result['categories']:
        out.append('本週沒有資料。')

    out += ['', '## 前 5 大痛點', '']
    for point in result['pain_points']:
        links = '、'.join('[#%s](%s)' % (ISSUE_URL.fullmatch(url).group(1), url) for url in point['open_issues'])
        out.append('- %s / %s：%d 件，未結案問題：%s' % (
            _line(point['category']), _line(point['topic']), point['tickets'], links or '無'))
    if not result['pain_points']:
        out.append('本週沒有客戶來信。')

    out += ['', '## FAQ 與 Playbook 更新建議', '']
    for p in result['proposals']:
        out += ['%d. 更新 %s：%s / %s（您改了 %d 件）' % (
                    p['number'], p['target'], _line(p['category']), _line(p['topic']), p['edited_tickets']),
                '   - 原稿：%s' % _excerpt(p['bot_draft']), '   - 建議改為：%s' % _excerpt(p['final_sent'])]
    if result['proposals']:
        out += ['', '回覆編號即可同意，例如「同意 1」。寫入文件前會先移除客戶個人資料。']
    else:
        out.append('本週沒有改過的草稿，沒有建議。')
    return '\n'.join(out) + '\n'


# Close the loop

def close_loop(issue, ticket, send_action, send_actions, summary=None):
    """The L1 Item that tells a customer their bug is fixed. Refused until the fix is done and deployed.

    issue: {"url", "state", "state_reason", "deployed"}. ticket: {"project", "ticket_id", "subject", "lang", "issue"}.
    """
    url = _issue(issue['url'])
    if type(issue['deployed']) is not bool:
        raise ValueError('deployed must be true or false')
    lang = policy._one_of('lang', ticket['lang'], policy.LANGS)
    subject = ' '.join(policy._text('subject', ticket['subject']).split())
    reasons = []
    if _issue(ticket['issue']) != url:
        reasons.append('the ticket is linked to another issue')
    if policy._text('state', issue['state']).lower() != 'closed':
        reasons.append('the issue is not closed')
    # GitHub also closes an issue as not planned or duplicate. Neither means the bug is fixed.
    elif str(issue['state_reason']).lower() != 'completed':
        reasons.append('the issue was closed without a fix')
    if not issue['deployed']:
        reasons.append('the fix is not deployed')
    item = policy.item(ticket['project'], ticket['ticket_id'], subject, 'L1', lang,
                       FIXED_NOTICE[lang].format(subject=subject), send_action, send_actions, summary)
    return {'allowed': False, 'reasons': reasons} if reasons else {'allowed': True, 'issue': url, 'item': item}


# Command line

def _json(value):
    return json.dumps(value, ensure_ascii=False, default=datetime.isoformat)


def _record(path, row, level):
    """Add one row and answer from the ledger as it then stands.

    One exclusive lock covers the read, the write and the rollback, so a failed write can only ever take back its
    own bytes, never a row another process saved. Closing the file releases the lock, also after a crash.
    """
    line = (_json(row) + '\n').encode('utf-8')
    with open(os.open(path, os.O_RDWR | os.O_APPEND | os.O_CREAT, 0o600), 'a+b', buffering=0) as ledger:
        fcntl.flock(ledger, fcntl.LOCK_EX)
        # Owner only, also for a file that was already there: a draft can hold a customer's details.
        os.fchmod(ledger.fileno(), 0o600)
        ledger.seek(0)
        stored = ledger.read()
        if stored and not stored.endswith(b'\n'):
            raise ValueError('the last ledger line is cut off')
        result = record_edit(parse_ledger(stored.decode('utf-8'), edit_row), row, level)
        try:
            if ledger.write(line) != len(line):
                raise OSError('the ledger write was cut short, so nothing was recorded')
        except OSError:
            ledger.truncate(len(stored))
            raise
    return result


def _read(path):
    with open(path, 'rb') as ledger:
        # Waits for a record-edit in progress, so a digest never sees half a line.
        fcntl.flock(ledger, fcntl.LOCK_SH)
        return ledger.read().decode('utf-8')


def _read_push_log(path):
    """None without a path. An unreadable log is empty, so it never stops the digest."""
    if path is None:
        return None
    try:
        return Path(path).read_bytes()
    except OSError:
        return b''


def run(args, payload):
    if args.command == 'close-loop':
        return close_loop(**payload)
    if args.command == 'digest':
        return digest(parse_ledger(_read(args.tickets), ticket_row), parse_ledger(_read(args.edits), edit_row),
                      line_push_log=_read_push_log(args.line_push_log), **payload)
    level = policy._one_of('level', payload.pop('level'), policy.LEVELS)
    row = edit_row(**payload)
    return _record(args.edits, row, level)


def main(argv):
    parser = argparse.ArgumentParser(
        prog='support-bot-digest.py', description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('record-edit').add_argument('--edits', required=True)
    weekly = commands.add_parser('digest')
    weekly.add_argument('--tickets', required=True)
    weekly.add_argument('--edits', required=True)
    weekly.add_argument('--line-push-log')
    commands.add_parser('close-loop')
    args = parser.parse_args(argv)
    try:
        payload = json.load(sys.stdin)
        if not isinstance(payload, dict):
            raise ValueError('input must be a JSON object')
        result = run(args, payload)
    except KeyError as error:
        print('support-bot-digest: missing field %s' % error, file=sys.stderr)
        return 2
    except (ValueError, TypeError, AttributeError, OSError) as error:
        print('support-bot-digest: %s' % error, file=sys.stderr)
        return 2
    print(_json(result))
    return 0 if result.get('allowed', True) else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
