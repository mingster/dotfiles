#!/usr/bin/env python3
"""Move one repo to the 22 label issue set (dotfiles#1216, dotfiles#3390).

usage: issue-labels-migrate.py OWNER/REPO [--apply] [--delete-old]

Dry run by default. It prints counts, manual-choice issues, and blocker-move notices.
--apply creates missing labels and writes every state change through move_issue in
script/issue_state.py. --delete-old (with --apply) deletes retired labels that are not
carried by any open issue or open PR, keeping any still in use and exiting 1.
"""
import argparse
import importlib.util
import json
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Set, Tuple


def _load_issue_state() -> Any:
    mod_name = 'dotfiles_issue_state'
    cached = sys.modules.get(mod_name)
    if cached is not None:
        return cached
    state_path = Path(__file__).resolve().parent / 'issue_state.py'
    spec = importlib.util.spec_from_file_location(mod_name, state_path)
    if spec is None or spec.loader is None:
        raise RuntimeError('cannot load %s' % state_path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


issue_state = _load_issue_state()

NEW_LABELS = {
    'needs-triage': ('Brief incomplete or awaiting priority and routing review', 'fbca04'),
    'ready-for-agent': ('Lint clean brief, one P label, no hold label, no open blockedBy edge', '0e8a16'),
    'needs-redesign': ('PR failed Verdict or Review twice; PR-only, cron closes after guards', 'b60205'),
    'P0': ('Production down, security hole, wrong money amount, broken trunk', 'b60205'),
    'P1': ('Core workflow broken without a workaround', 'd93f0b'),
    'P2': ('Standard unit of work (default)', 'fbca04'),
    'P3': ('Minor polish or cleanup', 'c2e0c6'),
    'size:S': ('Light tier unit', 'bfdadc'),
    'size:L': ('Strong tier unit, Strong PR review', '5319e7'),
    'role:pm': ('Routes to architect-pm', '1d76db'),
    'role:qa': ('Routes to qa-sdet', '1d76db'),
    'role:ops': ('Routes to release-manager', '1d76db'),
    'role:secops': ('Routes to secops-finops', '1d76db'),
    'role:growth': ('Routes to sales-marketing', '1d76db'),
    'role:ux': ('Routes to ux-uat', '1d76db'),
    'role:support': ('Routes to support-csm', '1d76db'),
    'role:muggle': ('Routes to code-blind muggle (coordinator scratch-folder dispatch)', '1d76db'),
    'blocked': ('Waiting on an external dependency or reporter detail', 'e99695'),
    'owner': ('Waiting on the owner', 'e99695'),
    'tracking': ('Umbrella issue; never dispatched to one builder', 'cccccc'),
}
# Board status labels (docs/agents/labels.md, Status).
# status:進行中 is one of the six state labels; status:ideas is for closed issues only.
STATUS_LABELS = {
    'status:進行中': ('A worker is building it now', '1d76db'),
    'status:ideas': ('Ideas and deferred concepts waiting for real demand', 'BFD4F2'),
}
ALL_LABELS = {**NEW_LABELS, **STATUS_LABELS}

STATES: Tuple[str, ...] = issue_state.STATES
PRIORITY: Tuple[str, ...] = ('P0', 'P1', 'P2', 'P3')
P_SOURCES: Tuple[str, ...] = ('bug', 'hotfix', 'incident')
DEFERRED_SOURCES: Tuple[str, ...] = ('deferred', 'after-go-live', 'phase-2', 'backlog')
OWNER_SOURCES: Tuple[str, ...] = ('status:等你決定', 'owner-action', 'owner-gated', 'needs-owner-shots')
BLOCKED_SOURCES: Tuple[str, ...] = ('needs Meta app',)
TRACKING_SOURCES: Tuple[str, ...] = ('spec',)

# Simple non-state retired label rewrites (name -> replacement or None to drop).
NON_STATE_RETIRED: Dict[str, Optional[str]] = {
    'design:architect': 'size:L',
    'design:arena': 'size:L',
    'review-strong': 'size:L',
    'area:e2e': 'role:qa',
    'secops': 'role:secops',
    'role:dev': None,
    'design:none': None,
    'design:review': None,
    'Elon decision pending': None,
    'enhancement': None,
    'documentation': None,
    'dependencies': None,
    'javascript': None,
    'duplicate': None,
    'good first issue': None,
    'help wanted': None,
    'invalid': None,
    'question': None,
    'wontfix': None,
}

# Retired labels removed by --delete-old when no open issue or open PR carries them.
# needs-redesign stays for PRs, status:進行中 is a state, status:ideas stays for closed issues.
RETIRED: Dict[str, Optional[str]] = {
    **NON_STATE_RETIRED,
    'needs-elon': None,
    'deferred': None,
    'status:接下來': 'ready-for-agent',
    'status:等你決定': 'owner',
    'after-go-live': None,
    'phase-2': None,
    'backlog': None,
    'ready-for-human': 'owner',
    'owner-action': 'owner',
    'owner-gated': 'owner',
    'needs-owner-shots': 'owner',
    'needs-info': None,
    'needs Meta app': 'blocked',
    'spec': 'tracking',
    'bug': None,
    'hotfix': None,
    'incident': None,
}

MIGRATE_REASON = 'board label migration (dotfiles#3390)'

# Temporary marker labels kept across the first move of a 2-step transition so a failure on the
# second move stays visible on GitHub and is recovered by the next --apply run.
PENDING_MARKERS: Dict[str, str] = {
    'owner': 'migrate:pending-owner',
    'blocked': 'migrate:pending-blocked',
    'tracking': 'migrate:pending-tracking',
}
MARKER_TO_STATE: Dict[str, str] = {marker: state for state, marker in PENDING_MARKERS.items()}
MARKER_META: Dict[str, Tuple[str, str]] = {
    'migrate:pending-owner': ('Migration in progress: move to owner; do not promote', 'e99695'),
    'migrate:pending-blocked': ('Migration in progress: move to blocked; do not promote', 'e99695'),
    'migrate:pending-tracking': ('Migration in progress: move to tracking; do not promote', 'cccccc'),
}


@dataclass(frozen=True)
class IssueDecision:
    target_state: Optional[str]
    extra_add: Tuple[str, ...] = ()
    extra_remove: Tuple[str, ...] = ()
    manual_choices: Tuple[str, ...] = ()
    blocker_to_child: bool = False


@dataclass(frozen=True)
class PlannedMove:
    actor: str
    to_state: str
    add_labels: Tuple[str, ...] = ()
    remove_labels: Tuple[str, ...] = ()


@dataclass(frozen=True)
class PlannedChange:
    number: int
    current: Tuple[str, ...]
    decision: IssueDecision
    moves: Tuple[PlannedMove, ...]
    net_add: Tuple[str, ...]
    net_remove: Tuple[str, ...]


@dataclass(frozen=True)
class MigrationPlan:
    changes: Tuple[PlannedChange, ...]
    manual: Tuple[Tuple[int, Tuple[str, ...]], ...]
    blocker_moves: Tuple[int, ...]


def gh(args: List[str], run: Callable[..., Any] = subprocess.run) -> str:
    try:
        proc = run(['gh'] + args, capture_output=True, text=True, timeout=60, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError('gh %s failed: %s' % (' '.join(args[:2]), exc)) from exc
    if proc.returncode != 0:
        raise RuntimeError('gh %s failed: %s' % (' '.join(args[:2]), (proc.stderr or '').strip()[:200]))
    return proc.stdout


def _extract_names(entries: Any, kind: str) -> List[str]:
    if not isinstance(entries, list):
        raise RuntimeError('expected JSON array reading %s' % kind)
    names: List[str] = []
    for entry in entries:
        if not isinstance(entry, dict) or not isinstance(entry.get('name'), str):
            raise RuntimeError('malformed label entry reading %s' % kind)
        names.append(entry['name'])
    return names


def _parse_item_list(raw: str, kind: str) -> List[Dict[str, Any]]:
    try:
        data = json.loads(raw)
    except ValueError as exc:
        raise RuntimeError('malformed JSON reading %s' % kind) from exc
    if not isinstance(data, list):
        raise RuntimeError('expected JSON array reading %s' % kind)
    parsed: List[Dict[str, Any]] = []
    for row in data:
        if not isinstance(row, dict):
            raise RuntimeError('malformed entry reading %s' % kind)
        num = row.get('number')
        if isinstance(num, bool) or not isinstance(num, int) or num < 1:
            raise RuntimeError('invalid number reading %s' % kind)
        raw_labels = row.get('labels')
        if raw_labels is None:
            label_names: List[str] = []
        elif isinstance(raw_labels, list):
            label_names = []
            for entry in raw_labels:
                if isinstance(entry, str):
                    name = entry
                elif isinstance(entry, dict) and isinstance(entry.get('name'), str):
                    name = entry['name']
                else:
                    raise RuntimeError('malformed label entry reading %s #%d' % (kind, num))
                if name:
                    label_names.append(name)
        else:
            raise RuntimeError('malformed labels field reading %s #%d' % (kind, num))
        parsed.append({'number': num, 'labels': [{'name': n} for n in label_names]})
    return parsed


def classify_issue(labels: Iterable[str]) -> IssueDecision:
    """Classify an open issue's target state, non-state edits, or manual choices."""
    have = set(labels)
    manual: List[str] = []

    p_sources_present = [s for s in P_SOURCES if s in have]
    p_present = [p for p in PRIORITY if p in have]

    # Recover an interrupted 2-step migration marked during step 1.
    pending_markers_present = [m for m in MARKER_TO_STATE if m in have]
    if pending_markers_present:
        target_state = MARKER_TO_STATE[pending_markers_present[0]]
        blocker_to_child = target_state == 'tracking' and 'blocked' in have
    else:
        if p_sources_present and not p_present:
            manual.append('%s with no P label: PM picks P0/P1/P2/P3' % ', '.join(p_sources_present))

        if 'needs-info' in have:
            manual.append('needs-info: owner, or needs-triage if the PM can find out')

        has_owner_signal = 'owner' in have or bool(have & set(OWNER_SOURCES))
        has_tracking_signal = 'tracking' in have or bool(have & set(TRACKING_SOURCES))
        has_blocked_signal = 'blocked' in have or bool(have & set(BLOCKED_SOURCES))
        has_in_progress = 'status:進行中' in have
        has_ready = 'ready-for-agent' in have
        has_triage = 'needs-triage' in have

        deferred_present = [s for s in DEFERRED_SOURCES if s in have]
        has_other_state = (
            has_owner_signal or has_tracking_signal or has_blocked_signal or has_in_progress or has_triage
        )
        if deferred_present and not has_other_state:
            qualifier = 'with ready-for-agent' if has_ready else 'with no other state'
            manual.append(
                '%s %s: blocked with a date, or closed with status:ideas'
                % (', '.join(deferred_present), qualifier)
            )

        if 'ready-for-human' in have:
            has_resolving = (
                has_owner_signal or has_tracking_signal or has_blocked_signal or has_in_progress or has_ready
            )
            if not has_resolving:
                if has_triage:
                    manual.append(
                        'needs-triage with ready-for-human: owner if a question is posted, else needs-triage'
                    )
                else:
                    manual.append(
                        'ready-for-human alone: owner if a question is posted, else needs-triage'
                    )

        if manual:
            return IssueDecision(target_state=None, manual_choices=tuple(manual))

        if 'status:等你決定' in have:
            target_state = 'owner'
        elif has_blocked_signal and 'ready-for-human' in have:
            target_state = 'owner'
        elif has_tracking_signal and not has_owner_signal:
            target_state = 'tracking'
        elif has_in_progress:
            target_state = 'status:進行中'
        elif has_owner_signal:
            target_state = 'owner'
        elif has_tracking_signal:
            target_state = 'tracking'
        elif 'ready-for-human' in have:
            target_state = 'owner'
        elif has_blocked_signal:
            target_state = 'blocked'
        elif has_triage:
            target_state = 'needs-triage'
        elif has_ready:
            if 'needs-elon' in have or 'needs-redesign' in have:
                target_state = 'needs-triage'
            else:
                target_state = 'ready-for-agent'
        else:
            target_state = 'needs-triage'

        blocker_to_child = target_state == 'tracking' and 'blocked' in have

    managed = set(STATES) | set(issue_state.RETIRED_BOARD_LABELS)
    extra_add: Set[str] = set()
    extra_remove: Set[str] = set()
    for name in have:
        if name in managed:
            continue
        if name in NON_STATE_RETIRED:
            replacement = NON_STATE_RETIRED[name]
            extra_remove.add(name)
            if replacement and replacement not in have:
                extra_add.add(replacement)
        elif name in RETIRED or name == 'needs-redesign' or name in MARKER_TO_STATE:
            extra_remove.add(name)

    if len(p_present) > 1:
        extra_remove.update(p_present[1:])

    extra_add -= have
    extra_remove -= extra_add

    return IssueDecision(
        target_state=target_state,
        extra_add=tuple(sorted(extra_add)),
        extra_remove=tuple(sorted(extra_remove)),
        manual_choices=(),
        blocker_to_child=blocker_to_child,
    )


def _apply_planned_edit(
    current_labels: Iterable[str],
    to_state: str,
    add_labels: Iterable[str],
    remove_labels: Iterable[str],
) -> Tuple[Set[str], List[str], List[str]]:
    to_add, to_remove = issue_state.plan_edit(
        current_labels,
        to_state,
        add_labels=add_labels,
        remove_labels=remove_labels,
    )
    after = (set(current_labels) | set(to_add)) - set(to_remove)
    return after, to_add, to_remove


def plan_moves(current_labels: Iterable[str], decision: IssueDecision) -> List[PlannedMove]:
    """Build ordered cron/pm moves permitted by script/issue_state.py."""
    if decision.target_state is None:
        return []
    cur = set(current_labels)
    target = decision.target_state
    extra_add = decision.extra_add
    extra_remove = decision.extra_remove

    to_add, to_remove = issue_state.plan_edit(
        cur, target, add_labels=extra_add, remove_labels=extra_remove
    )
    if not to_add and not to_remove:
        return []

    for actor in ('pm', 'cron'):
        ok, _note = issue_state.check_transition(cur, target, actor)
        if ok:
            return [PlannedMove(actor=actor, to_state=target, add_labels=extra_add, remove_labels=extra_remove)]

    if target != 'needs-triage':
        marker = PENDING_MARKERS.get(target)
        for actor1 in ('pm', 'cron'):
            ok1, _note1 = issue_state.check_transition(cur, 'needs-triage', actor1)
            if not ok1:
                continue
            step1_add = (marker,) if (marker and marker not in cur) else ()
            step1_rm = tuple(h for h in issue_state.old_holds_on(cur) if h in extra_remove) if actor1 == 'pm' else ()
            mid, _a1, _r1 = _apply_planned_edit(cur, 'needs-triage', step1_add, step1_rm)
            rem_remove_set = {lbl for lbl in extra_remove if lbl not in step1_rm}
            if marker:
                rem_remove_set.add(marker)
            rem_remove = tuple(sorted(rem_remove_set))
            for actor2 in ('pm', 'cron'):
                ok2, _note2 = issue_state.check_transition(mid, target, actor2)
                if ok2:
                    return [
                        PlannedMove(actor=actor1, to_state='needs-triage', add_labels=step1_add, remove_labels=step1_rm),
                        PlannedMove(actor=actor2, to_state=target, add_labels=extra_add, remove_labels=rem_remove),
                    ]

    return [PlannedMove(actor='pm', to_state=target, add_labels=extra_add, remove_labels=extra_remove)]


def plan(issues: Iterable[Dict[str, Any]]) -> MigrationPlan:
    """Compute planned moves, manual-choice issues, and tracking/blocked notices."""
    changes: List[PlannedChange] = []
    manual: List[Tuple[int, Tuple[str, ...]]] = []
    blocker_moves: List[int] = []

    for issue in issues:
        number = issue['number']
        current = tuple(sorted({entry['name'] for entry in issue.get('labels') or []}))
        decision = classify_issue(current)
        if decision.manual_choices:
            manual.append((number, decision.manual_choices))
            continue
        moves = plan_moves(current, decision)
        if not moves:
            continue
        sim = set(current)
        for step in moves:
            sim, _a, _r = _apply_planned_edit(sim, step.to_state, step.add_labels, step.remove_labels)
        net_add = tuple(sorted(sim - set(current)))
        net_remove = tuple(sorted(set(current) - sim))
        if not net_add and not net_remove:
            continue
        changes.append(PlannedChange(
            number=number,
            current=current,
            decision=decision,
            moves=tuple(moves),
            net_add=net_add,
            net_remove=net_remove,
        ))
        if decision.blocker_to_child:
            blocker_moves.append(number)

    return MigrationPlan(
        changes=tuple(changes),
        manual=tuple(manual),
        blocker_moves=tuple(blocker_moves),
    )


def _index_label_usage(items: Iterable[Dict[str, Any]]) -> Dict[str, List[int]]:
    usage: Dict[str, List[int]] = {}
    for item in items:
        num = item['number']
        for entry in item.get('labels') or []:
            name = entry['name']
            usage.setdefault(name, []).append(num)
    for nums in usage.values():
        nums.sort()
    return usage


def _format_refs(kind: str, nums: List[int]) -> str:
    label = kind if len(nums) == 1 else '%ss' % kind
    return 'open %s %s' % (label, ', '.join('#%d' % n for n in nums))


def _half_done_note(number: int, prev_step: Optional[PlannedMove], apply: bool) -> str:
    if not apply or prev_step is None:
        return ''
    markers = [m for m in prev_step.add_labels if m in MARKER_TO_STATE]
    marker_note = (' with marker %s' % ', '.join(markers)) if markers else ''
    return ' (step 1 already moved #%d to %s%s; rerun --apply to finish)' % (
        number, prev_step.to_state, marker_note
    )


def _execute_moves(
    repo: str,
    changes: Iterable[PlannedChange],
    *,
    apply: bool,
    run: Callable[..., Any],
) -> Tuple[int, bool]:
    relabeled = 0
    had_error = False
    for change in changes:
        cur = set(change.current)
        issue_ok = True
        prev_step: Optional[PlannedMove] = None
        for step in change.moves:
            try:
                res = issue_state.move_issue(
                    repo,
                    change.number,
                    step.to_state,
                    step.actor,
                    MIGRATE_REASON,
                    apply=apply,
                    add_labels=step.add_labels,
                    remove_labels=step.remove_labels,
                    current_labels=sorted(cur),
                    run=run,
                )
            except (issue_state.IssueStateUsageError, issue_state.IssueReadError) as exc:
                suffix = _half_done_note(change.number, prev_step, apply)
                print(
                    'issue-labels-migrate: #%d move to %s (%s) failed: %s%s'
                    % (change.number, step.to_state, step.actor, exc, suffix),
                    file=sys.stderr,
                )
                had_error = True
                issue_ok = False
                break
            if res.exit_code != 0:
                kind = 'refused' if res.refused else 'failed'
                suffix = _half_done_note(change.number, prev_step, apply)
                print(
                    'issue-labels-migrate: #%d move to %s (%s) %s: %s%s'
                    % (change.number, step.to_state, step.actor, kind, res.message, suffix),
                    file=sys.stderr,
                )
                had_error = True
                issue_ok = False
                break
            cur = (cur | set(res.to_add)) - set(res.to_remove)
            prev_step = step
        if issue_ok:
            relabeled += 1
    return relabeled, had_error


def main(argv: Optional[List[str]] = None, run: Callable[..., Any] = subprocess.run) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('repo', nargs='?')
    ap.add_argument('--apply', action='store_true')
    ap.add_argument('--delete-old', action='store_true')
    ap.add_argument(
        '--print-labels',
        action='store_true',
        help='print name|color|description for every label this script creates, then exit',
    )
    args = ap.parse_args(argv)
    if args.print_labels:
        for name, (description, color) in ALL_LABELS.items():
            print('%s|%s|%s' % (name, color, description))
        return 0
    if not args.repo:
        ap.error('repo is required')
    if args.delete_old and not args.apply:
        ap.error('--delete-old needs --apply')

    try:
        existing_raw = json.loads(gh(
            ['label', 'list', '--repo', args.repo, '--limit', '500', '--json', 'name'], run
        ))
        existing = set(_extract_names(existing_raw, 'labels'))
        issues = _parse_item_list(gh(
            ['issue', 'list', '--repo', args.repo, '--state', 'open', '--limit', '1000',
             '--json', 'number,labels'], run
        ), 'open issues')
    except (RuntimeError, ValueError) as exc:
        print('issue-labels-migrate: %s' % exc, file=sys.stderr)
        return 1

    to_create = [name for name in ALL_LABELS if name not in existing]
    migration = plan(issues)
    old_present = [name for name in RETIRED if name in existing]

    print(
        '%s: %d open issues, %d labels to create, %d issues to relabel, %d manual, %d retired labels present'
        % (
            'apply' if args.apply else 'dry run',
            len(issues),
            len(to_create),
            len(migration.changes),
            len(migration.manual),
            len(old_present),
        )
    )
    adds: Dict[str, int] = {}
    removes: Dict[str, int] = {}
    for change in migration.changes:
        for name in change.net_add:
            adds[name] = adds.get(name, 0) + 1
        for name in change.net_remove:
            removes[name] = removes.get(name, 0) + 1
    for name in sorted(adds):
        print('  add %s: %d' % (name, adds[name]))
    for name in sorted(removes):
        print('  remove %s: %d' % (name, removes[name]))

    if migration.manual:
        print('manual choice required (unchanged):')
        for number, choices in migration.manual:
            print('  #%d: %s' % (number, '; '.join(choices)))

    if migration.blocker_moves:
        print('move blocker line to a child:')
        for number in migration.blocker_moves:
            print('  #%d: tracking replaces blocked' % number)

    if not args.apply:
        _count, had_dry_error = _execute_moves(args.repo, migration.changes, apply=False, run=run)
        return 1 if had_dry_error else 0

    needed_markers = sorted({
        lbl
        for change in migration.changes
        for step in change.moves
        for lbl in step.add_labels
        if lbl in MARKER_TO_STATE
    })
    markers_to_create = [m for m in needed_markers if m not in existing]
    markers_present = sorted({m for m in MARKER_TO_STATE if m in existing} | set(needed_markers))

    try:
        for name in to_create:
            description, color = ALL_LABELS[name]
            gh(['label', 'create', name, '--repo', args.repo, '--description', description, '--color', color], run)
        for marker in markers_to_create:
            description, color = MARKER_META[marker]
            gh(['label', 'create', marker, '--repo', args.repo, '--description', description, '--color', color], run)
    except RuntimeError as exc:
        print('issue-labels-migrate: %s' % exc, file=sys.stderr)
        return 1

    relabeled, had_move_error = _execute_moves(args.repo, migration.changes, apply=True, run=run)
    if had_move_error:
        return 1

    deleted = 0
    kept: List[str] = []
    if markers_present or args.delete_old:
        try:
            live_issues = _parse_item_list(gh(
                ['issue', 'list', '--repo', args.repo, '--state', 'open', '--limit', '1000',
                 '--json', 'number,labels'], run
            ), 'open issues')
            live_prs: List[Dict[str, Any]] = []
            if args.delete_old:
                live_prs = _parse_item_list(gh(
                    ['pr', 'list', '--repo', args.repo, '--state', 'open', '--limit', '1000',
                     '--json', 'number,labels'], run
                ), 'open PRs')
        except RuntimeError as exc:
            print('issue-labels-migrate: %s' % exc, file=sys.stderr)
            return 1

        issue_usage = _index_label_usage(live_issues)
        pr_usage = _index_label_usage(live_prs) if args.delete_old else {}

        try:
            for marker in markers_present:
                if marker not in issue_usage:
                    gh(['label', 'delete', marker, '--repo', args.repo, '--yes'], run)
            if args.delete_old:
                for name in old_present:
                    reasons: List[str] = []
                    if name in issue_usage:
                        reasons.append(_format_refs('issue', issue_usage[name]))
                    if name in pr_usage:
                        reasons.append(_format_refs('PR', pr_usage[name]))
                    if reasons:
                        print(
                            'issue-labels-migrate: keep %s: still on %s' % (name, '; '.join(reasons)),
                            file=sys.stderr,
                        )
                        kept.append(name)
                        continue
                    gh(['label', 'delete', name, '--repo', args.repo, '--yes'], run)
                    deleted += 1
        except RuntimeError as exc:
            print('issue-labels-migrate: %s' % exc, file=sys.stderr)
            return 1

    if kept:
        print('done: %d created, %d relabeled, %d deleted, %d kept' % (len(to_create), relabeled, deleted, len(kept)))
        return 1

    print('done: %d created, %d relabeled, %d deleted' % (len(to_create), relabeled, deleted))
    return 0


if __name__ == '__main__':
    sys.exit(main())
