"""Unit tests for #3327: dedicated locale/copy lane in fleet-watch multi-lane scheduling
and tightened segment-aware locale file overlap protection."""
import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

FW_PATH = Path(__file__).resolve().parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_locale_lane', FW_PATH)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

DOT = 'owner/dotfiles'
APP_A = 'owner/project-a'
APP_B = 'owner/project-b'
NOW = 1_700_000_000.0


def make_issue(number, title, labels=('P1',), files=('src/a.py',), created='2026-01-01T00:00:00Z'):
    allowed = '\n'.join('- %s' % f for f in files)
    body = '## Acceptance\n- [ ] done\n\n## Allowed files\n%s\n' % allowed
    all_labels = ['ready-for-agent', 'size:M'] + list(labels)
    return {
        'number': number,
        'title': title,
        'body': body,
        'comments': [],
        'labels': [{'name': n} for n in all_labels],
        'createdAt': created,
        'updatedAt': created,
    }


def scan_config(repos=None, work_order=None):
    repos = repos or [APP_A]
    roots = {r: '/work/%s' % r.rsplit('/', 1)[-1] for r in repos}
    cfg = {
        'issue_scan': {
            'enabled': True,
            'repos': repos,
            'repo_roots': roots,
            'run': 'run_loc',
            'from_terminal': 'term_coord',
            'host': 'local',
            'agent': 'antigravity',
            'model': 'gemini-helium-high',
            'rework_agent': 'antigravity',
            'rework_model': 'gemini-helium-high',
            'backlog_sweep_interval_seconds': 10 ** 9,
        },
        'local_host': 'local',
        'host_caps': {'local': 18},
    }
    if work_order is not None:
        cfg['work_order'] = work_order
    return cfg


class LocaleIssueClassification(unittest.TestCase):
    def test_title_prefixes_classify_as_locale_lane(self):
        for title in (
            'copy(jp): approved customer and account lines',
            'copy(id,vi,th): footer company name',
            'copy(ios): update food store slot chip wording',
            'copy(app): consolidate approved EN and JP mobile wording',
            '[copy] Japanese customer pages wording (#901)',
            'locale(en): refresh billing copy',
            'i18n(web): align empty-state labels',
            'chore(mobile): put the payment setup text in both store apps',
            'chore(mobile): sync checkout wording',
        ):
            with self.subTest(title=title):
                row = make_issue(1, title, files=('web/src/app/orders/page.tsx',))
                self.assertTrue(fw.is_locale_issue(APP_A, row))
                self.assertEqual(fw.issue_platform_rank(APP_A, row), fw.LOCALE_PLATFORM_RANK)

    def test_strict_locale_catalog_allowed_files_classify_as_locale_lane(self):
        catalog_only = make_issue(
            10,
            'chore: update customer catalog entries',
            files=(
                'web/src/app/i18n/locales/en/customer.json',
                'web/src/app/i18n/__tests__/locale-contract.test.ts',
                'changelog.d/10-customer-copy.md',
            ),
        )
        self.assertTrue(fw.is_locale_issue(APP_A, catalog_only))
        self.assertEqual(fw.issue_platform_rank(APP_A, catalog_only), fw.LOCALE_PLATFORM_RANK)

        mobile_catalog_only = make_issue(
            11,
            'chore: sync app catalogs',
            files=(
                'ios/App/Resources/Localizable.xcstrings (via bin/sync-ios-locales.ts)',
                'android/app/src/main/res/values-ja/strings_rsvp.xml (via bin/sync-android-locales.ts)',
                'web/src/lib/mobile/__tests__/sync-ios-locales.test.ts',
                'web/src/lib/mobile/__tests__/sync-android-locales.test.ts',
                'changelog.d/11-sync.md',
            ),
        )
        self.assertTrue(fw.is_locale_issue(APP_A, mobile_catalog_only))

    def test_non_locale_issues_stay_in_feature_lanes(self):
        mixed = make_issue(
            20,
            'feat(orders): add tip banner',
            files=(
                'web/src/app/orders/page.tsx',
                'web/src/app/i18n/locales/en/customer.json',
            ),
        )
        self.assertFalse(fw.is_locale_issue(APP_A, mixed))
        self.assertEqual(fw.issue_platform_rank(APP_A, mixed), 0)

        changelog_only = make_issue(21, 'chore: note release', files=('changelog.d/21.md',))
        self.assertFalse(fw.is_locale_issue(APP_A, changelog_only))

        ios_fix_mentioning_copy = make_issue(22, 'fix(ios): match the web copy', files=('ios/App/View.swift',))
        self.assertFalse(fw.is_locale_issue(APP_A, ios_fix_mentioning_copy))
        self.assertEqual(fw.issue_platform_rank(APP_A, ios_fix_mentioning_copy), 2)

        dotfiles_copy = make_issue(23, 'copy(docs): tighten wording', files=('docs/agents/fleet-watch.md',))
        self.assertFalse(fw.is_locale_issue(DOT, dotfiles_copy))
        self.assertEqual(fw.issue_platform_rank(DOT, dotfiles_copy), 0)


class LocaleLaneScheduling(unittest.TestCase):
    def test_single_repo_interleaves_locale_as_dedicated_lane(self):
        cfg = scan_config(repos=[APP_A], work_order={})
        candidates = [
            (APP_A, make_issue(1, 'feat(web): a', files=('web/a.ts',))),
            (APP_A, make_issue(2, 'feat(web): b', files=('web/b.ts',))),
            (APP_A, make_issue(3, 'feat(liff): c', files=('web/liff.ts',))),
            (APP_A, make_issue(4, 'feat(ios): d', files=('ios/d.swift',))),
            (APP_A, make_issue(5, 'feat(android): e', files=('android/e.kt',))),
            (APP_A, make_issue(6, 'copy(en): customer wording', files=('web/src/app/i18n/locales/en/customer.json',))),
            (APP_A, make_issue(7, '[copy] jp customer wording', files=('web/src/app/i18n/locales/jp/customer.json',))),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [APP_A])
        self.assertEqual([r['number'] for _repo, r in ordered], [1, 3, 4, 5, 6, 2, 7])

    def test_multi_repo_with_queue_groups_gives_locale_its_own_lane(self):
        cfg = scan_config(
            repos=[DOT, APP_A],
            work_order={
                'queue_groups': [
                    {'name': 'dotfiles', 'repo': DOT},
                    {'name': 'project-a', 'repo': APP_A},
                ]
            },
        )
        candidates = [
            (DOT, make_issue(1, 'fix(fleet-watch): a', files=('script/a.py',))),
            (DOT, make_issue(2, 'fix(fleet-watch): b', files=('script/b.py',))),
            (APP_A, make_issue(11, 'feat(web): w1', files=('web/w1.ts',))),
            (APP_A, make_issue(12, 'feat(web): w2', files=('web/w2.ts',))),
            (APP_A, make_issue(13, 'copy(en): l1', files=('web/src/app/i18n/locales/en/customer.json',))),
            (APP_A, make_issue(14, 'chore: l2', files=('web/src/app/i18n/locales/jp/customer.json',))),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [DOT, APP_A])
        self.assertEqual([r['number'] for _repo, r in ordered], [1, 11, 13, 2, 12, 14])

    def test_p0_and_main_red_priority_stay_ahead_of_locale_lane(self):
        cfg = scan_config(repos=[DOT, APP_A], work_order={})
        red = make_issue(99, fw.MAIN_RED_TITLE_PREFIX + ' ci', labels=('P2',), files=('web/ci.ts',))
        p0_locale = make_issue(
            88,
            'chore(mobile): put the payment setup text in both store apps',
            labels=('P0',),
            files=('ios/App/Resources/Localizable.xcstrings',),
        )
        candidates = [
            (DOT, make_issue(1, 'fix(script): a', files=('script/a.py',))),
            (APP_A, make_issue(11, 'feat(web): w1', files=('web/w1.ts',))),
            (APP_A, make_issue(12, 'copy(en): l1', files=('web/src/app/i18n/locales/en/customer.json',))),
            (APP_A, red),
            (APP_A, p0_locale),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [DOT, APP_A])
        self.assertEqual([r['number'] for _repo, r in ordered], [99, 88, 1, 11, 12])


class LocaleOverlapProtection(unittest.TestCase):
    def test_allowed_paths_expands_braces_and_strips_via_notes(self):
        row = make_issue(
            50,
            'copy(id,vi,th): footer wording',
            files=(
                '`web/src/app/i18n/locales/{id,vi,th}/customer.json`',
                '`ios/App/Resources/Localizable.xcstrings` (via `bin/sync-ios-locales.ts`)',
            ),
        )
        self.assertEqual(
            fw.issue_scan_allowed_paths(row),
            [
                'web/src/app/i18n/locales/id/customer.json',
                'web/src/app/i18n/locales/vi/customer.json',
                'web/src/app/i18n/locales/th/customer.json',
                'ios/App/Resources/Localizable.xcstrings',
            ],
        )

    def test_paths_meet_distinguishes_non_overlapping_locale_globs(self):
        self.assertFalse(fw._paths_meet(
            'web/src/app/i18n/locales/*/mobile.json',
            'web/src/app/i18n/locales/en/customer.json',
        ))
        self.assertFalse(fw._paths_meet(
            'web/src/app/i18n/locales/*/mobile.json',
            'web/src/app/i18n/locales/jp/customer.json',
        ))
        self.assertFalse(fw._paths_meet(
            'web/src/app/i18n/locales/*/mobile.json',
            'web/src/app/i18n/locales/*/customer.json',
        ))
        self.assertFalse(fw._paths_meet(
            'android/app/src/main/res/values*/strings_rsvp.xml',
            'android/app/src/main/res/values-ja/strings_orders.xml',
        ))
        self.assertFalse(fw._paths_meet(
            'web/src/app/i18n/locales/{id,vi,th}/customer.json',
            'web/src/app/i18n/locales/en/customer.json',
        ))
        self.assertTrue(fw._paths_meet(
            'web/src/app/i18n/locales/*/mobile.json',
            'web/src/app/i18n/locales/en/mobile.json',
        ))
        self.assertTrue(fw._paths_meet(
            'web/src/app/i18n/locales/{en,jp}/customer.json',
            'web/src/app/i18n/locales/jp/customer.json',
        ))
        self.assertTrue(fw._paths_meet(
            'android/app/src/main/res/values*/strings*.xml',
            'android/app/src/main/res/values-ja/strings_rsvp.xml',
        ))
        self.assertTrue(fw._paths_meet(
            'ios/App/Resources/Localizable.xcstrings',
            'ios/App/Resources/Localizable.xcstrings',
        ))

    def _run_scan(self, ready_issues, claimed_issues=(), open_prs=(), start_worker=None):
        cfg = scan_config(
            repos=[APP_A],
            work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18, 'max_starts_per_pass': 10},
        )
        starts = []

        def default_start(cmd):
            starts.append(cmd)
            return 0

        fleet_watch_test_env.guard_gh_writes(self)
        state = {'issue_scan_backlog_sweep_at': NOW}
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            try:
                _n, bits = fw.issue_scan_pass(
                    cfg, state, NOW, [],
                    list_issues=lambda repo: list(ready_issues) if repo == APP_A else [],
                    pr_fetch=lambda repo: list(open_prs) if repo == APP_A else [],
                    list_claimed=lambda repo: list(claimed_issues) if repo == APP_A else [],
                    gate_check=lambda _c: True,
                    admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 18},
                    start_worker=start_worker or default_start,
                )
            finally:
                fw._PASS = None
        return state, bits, starts

    def test_distinct_locale_files_run_in_parallel_without_false_overlap_held(self):
        claimed = [
            make_issue(90, 'copy(mobile): mobile strings', files=('web/src/app/i18n/locales/*/mobile.json',)),
        ]
        open_prs = [
            {
                'number': 91,
                'state': 'OPEN',
                'body': 'Closes #89',
                'files': [{'path': 'web/src/app/i18n/locales/tw/customer.json'}],
            },
        ]
        ready = [
            make_issue(101, '[copy] English customer pages', files=('web/src/app/i18n/locales/en/customer.json',)),
            make_issue(102, '[copy] Japanese customer pages', files=('web/src/app/i18n/locales/jp/customer.json',)),
            make_issue(
                103,
                'copy(id,vi,th): footer company name',
                files=('web/src/app/i18n/locales/{id,vi,th}/customer.json',),
            ),
        ]
        _state, bits, starts = self._run_scan(ready, claimed_issues=claimed, open_prs=open_prs)
        started = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(started, [101, 102, 103], bits)
        self.assertEqual(len(starts), 3)
        self.assertFalse(any('overlap_held' in b for b in bits), bits)

    def test_same_pass_duplicate_xcstrings_rejects_second_with_overlap_held(self):
        ready = [
            make_issue(
                201,
                'chore(mobile): payment setup text in both store apps',
                files=('ios/App/Resources/Localizable.xcstrings', 'changelog.d/201.md'),
            ),
            make_issue(
                202,
                'copy(app): consolidate mobile wording',
                files=('ios/App/Resources/Localizable.xcstrings', 'changelog.d/202.md'),
            ),
        ]
        _state, bits, starts = self._run_scan(ready)
        started = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(started, [201], bits)
        self.assertEqual(len(starts), 1)
        self.assertIn('issue_start_overlap=201', bits)
        self.assertIn('issue_deferred=202:overlap_held', bits)

    def test_same_pass_duplicate_jp_customer_json_serializes_while_en_runs_parallel(self):
        ready = [
            make_issue(301, '[copy] jp customer batch 1', files=('web/src/app/i18n/locales/jp/customer.json',)),
            make_issue(302, 'copy(jp): jp customer batch 2', files=('web/src/app/i18n/locales/jp/customer.json',)),
            make_issue(303, '[copy] en customer batch', files=('web/src/app/i18n/locales/en/customer.json',)),
        ]
        _state, bits, starts = self._run_scan(ready)
        started = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(started, [301, 303], bits)
        self.assertEqual(len(starts), 2)
        self.assertIn('issue_start_overlap=301', bits)
        self.assertIn('issue_deferred=302:overlap_held', bits)

    def test_open_pr_on_same_locale_file_holds_ready_issue_with_overlap_held(self):
        open_prs = [
            {
                'number': 400,
                'state': 'OPEN',
                'body': 'Closes #399',
                'files': [{'path': 'web/src/app/i18n/locales/jp/customer.json'}],
            },
        ]
        ready = [
            make_issue(401, '[copy] jp customer wording', files=('web/src/app/i18n/locales/jp/customer.json',)),
            make_issue(402, '[copy] en customer wording', files=('web/src/app/i18n/locales/en/customer.json',)),
        ]
        _state, bits, starts = self._run_scan(ready, open_prs=open_prs)
        started = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(started, [402], bits)
        self.assertEqual(len(starts), 1)
        self.assertIn('issue_start_overlap=400', bits)
        self.assertIn('issue_deferred=401:overlap_held', bits)

    def test_failed_first_locale_start_does_not_block_second_in_same_pass(self):
        ready = [
            make_issue(501, '[copy] jp customer batch 1', files=('web/src/app/i18n/locales/jp/customer.json',)),
            make_issue(502, 'copy(jp): jp customer batch 2', files=('web/src/app/i18n/locales/jp/customer.json',)),
        ]

        def fail_first(cmd):
            if '#501' in ' '.join(cmd):
                return fw.BabysitStartResult(4, 'worker-startup: refused: pull lock busy')
            return 0

        _state, bits, _starts = self._run_scan(ready, start_worker=fail_first)
        started = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(started, [502], bits)
        self.assertNotIn('issue_deferred=502:overlap_held', bits)


if __name__ == '__main__':
    unittest.main()
