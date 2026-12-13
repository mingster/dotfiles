"""worker-placement.py needs_browser_host (#2345): only a qa-sdet brief's header `Browser: no` lifts the browser rule."""
import importlib.util
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location('worker_placement', Path(__file__).parent.parent / 'worker-placement.py')
wp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wp)


class NeedsBrowserHost(unittest.TestCase):
    def needs(self, text):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'spec.md'
            path.write_text(text)
            return wp.needs_browser_host(path)

    def test_a_qa_verifier_needs_a_browser_by_default(self):
        self.assertTrue(self.needs('Worker role: qa-sdet\nRefs o/r#1\nSetup: none\n'))

    def test_browser_no_in_the_header_block_lifts_it(self):
        self.assertFalse(self.needs('Worker role: qa-sdet\nRefs o/r#1\nSetup: none\nBrowser: no\n\n## Acceptance\n'))

    def test_browser_no_after_the_header_block_does_not_count(self):
        self.assertTrue(self.needs('Worker role: qa-sdet\nRefs o/r#1\n\n> Browser: no\nBrowser: no\n'))

    def test_a_deploy_always_needs_a_browser(self):
        self.assertTrue(self.needs('Worker role: release-manager\nRefs o/r#1\nBrowser: no\n'))

    def test_other_roles_and_missing_briefs_need_none(self):
        self.assertFalse(self.needs('Worker role: fullstack-dev\nRefs o/r#1\n'))
        self.assertFalse(wp.needs_browser_host(None))


class RepoPathMapping(unittest.TestCase):
    def test_local_repo_path_maps_via_repo_roots_to_remote_hosts(self):
        cfg = {
            'local_host': 'host-primary',
            'repo_roots': {'owner/demo-app': '/Users/dev/projects/demo-app'},
            'worker_placement': {
                'repos': {
                    'host-remote-a': {'owner/demo-app': 'id:ra-demo'},
                    'host-remote-b': {'owner/demo-app': 'id:rb-demo'},
                },
            },
        }
        self.assertEqual(wp.translate_repo(cfg, 'host-remote-a', '/Users/dev/projects/demo-app'), 'id:ra-demo')
        self.assertEqual(wp.translate_repo(cfg, 'host-remote-b', 'path:/Users/dev/projects/demo-app/'), 'id:rb-demo')
        self.assertTrue(wp.host_has_repo_mapping(cfg, 'host-remote-a', 'host-primary', '/Users/dev/projects/demo-app'))
        self.assertTrue(wp.host_has_repo_mapping(cfg, 'host-remote-b', 'host-primary', '/Users/dev/projects/demo-app'))

    def test_local_repo_path_maps_via_per_host_repo_roots(self):
        cfg = {
            'local_host': 'host-primary',
            'repo_roots': {
                'owner/demo-app': {
                    'host-primary': '/Users/dev/projects/demo-app',
                    'host-remote-a': '/Users/ra/projects/demo-app',
                    'host-remote-b': '/Users/rb/projects/demo-app',
                },
            },
            'worker_placement': {},
        }
        self.assertEqual(
            wp.translate_repo(cfg, 'host-remote-a', '/Users/dev/projects/demo-app'),
            'path:/Users/ra/projects/demo-app',
        )
        self.assertEqual(
            wp.translate_repo(cfg, 'host-remote-b', '/Users/dev/projects/demo-app/'),
            'path:/Users/rb/projects/demo-app',
        )

    def test_translate_repo_uses_repo_path_fallback_when_id_unmapped(self):
        cfg = {
            'local_host': 'host-primary',
            'repo_roots': {'owner/demo-app': '/Users/dev/projects/demo-app'},
            'worker_placement': {
                'repos': {'host-remote-a': {'owner/demo-app': 'id:ra-demo'}},
            },
        }
        self.assertEqual(
            wp.translate_repo(cfg, 'host-remote-a', 'id:local-unknown', repo_path='/Users/dev/projects/demo-app'),
            'id:ra-demo',
        )

    def test_unmapped_repo_path_still_returns_none(self):
        cfg = {
            'local_host': 'host-primary',
            'repo_roots': {'owner/demo-app': '/Users/dev/projects/demo-app'},
            'worker_placement': {
                'repos': {'host-remote-a': {'owner/demo-app': 'id:ra-demo'}},
            },
        }
        self.assertIsNone(wp.translate_repo(cfg, 'host-remote-a', '/Users/dev/projects/other-app'))
        self.assertFalse(wp.host_has_repo_mapping(cfg, 'host-remote-a', 'host-primary', '/Users/dev/projects/other-app'))

    def test_pick_spreads_to_remote_host_for_local_repo_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            sensor = Path(tmp) / 'load.sh'
            sensor.write_text(
                '#!/usr/bin/env bash\n'
                'printf "host-primary cores=8 load=4.0 4.0 4.0\\n"\n'
                'printf "host-remote-a cores=8 load=0.5 0.5 0.5\\n"\n'
                'printf "host-remote-b cores=8 load=1.0 1.0 1.0\\n"\n'
            )
            cfg = {
                'local_host': 'host-primary',
                'host_caps': {'host-primary': 4, 'host-remote-a': 4, 'host-remote-b': 4},
                'host_load_ceilings': {'host-primary': 12, 'host-remote-a': 12, 'host-remote-b': 12},
                'repo_roots': {'owner/demo-app': '/Users/dev/projects/demo-app'},
                'worker_placement': {
                    'order': ['host-primary', 'host-remote-a', 'host-remote-b'],
                    'load_sensor': str(sensor),
                    'recent_file': str(Path(tmp) / 'recent.json'),
                    'repos': {
                        'host-remote-a': {'owner/demo-app': 'id:ra-demo'},
                        'host-remote-b': {'owner/demo-app': 'id:rb-demo'},
                    },
                },
            }
            orig_live = wp.live_worker_counts
            wp.live_worker_counts = lambda _cfg, _hosts: ({'host-primary': 2, 'host-remote-a': 0, 'host-remote-b': 0}, set(), set())
            try:
                result = wp.pick_host(cfg, None, '/Users/dev/projects/demo-app')
            finally:
                wp.live_worker_counts = orig_live
            self.assertTrue(result.get('ok'), result)
            self.assertEqual(result.get('host'), 'host-remote-a')
            self.assertEqual(result.get('repo'), 'id:ra-demo')

    def test_list_form_repo_roots_and_relative_path(self):
        import os
        import subprocess
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / 'list-app'
            repo.mkdir()
            subprocess.run(['git', '-C', str(repo), 'init', '-q'], check=True)
            subprocess.run(['git', '-C', str(repo), 'remote', 'add', 'origin', 'https://github.com/owner/list-app.git'], check=True)
            real_repo = str(repo.resolve())
            cfg = {
                'local_host': 'host-primary',
                'repo_roots': [real_repo],
                'worker_placement': {
                    'repos': {
                        'host-remote-a': {real_repo: 'id:ra-list'},
                        'host-remote-b': {'owner/list-app': 'id:rb-list'},
                    },
                },
            }
            self.assertEqual(wp.translate_repo(cfg, 'host-remote-a', 'owner/list-app'), 'id:ra-list')
            old_cwd = os.getcwd()
            try:
                os.chdir(real_repo)
                self.assertEqual(wp.translate_repo(cfg, 'host-remote-a', '.'), 'id:ra-list')
                self.assertEqual(wp.translate_repo(cfg, 'host-remote-b', '.'), 'id:rb-list')
            finally:
                os.chdir(old_cwd)


class ProviderHostFiltering(unittest.TestCase):
    """#2374: worker-placement.py filters grok_hosts and copilot_hosts consistently with usage-gate.py."""

    def _run_pick(self, pull_data, agent=None, local_host='host-primary', loads=None):
        import json
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sensor = tmp_path / 'load.sh'
            sensor.write_text(
                '#!/usr/bin/env bash\n' + (loads or (
                    'printf "host-primary cores=8 load=4.0 4.0 4.0\\n"\n'
                    'printf "host-a cores=8 load=0.5 0.5 0.5\\n"\n'
                    'printf "host-b cores=8 load=1.0 1.0 1.0\\n"\n'
                ))
            )
            pull = tmp_path / 'fleet-pull.json'
            if pull_data is not None:
                pull.write_text(json.dumps(pull_data))
            cfg = {
                'host_caps': {'host-primary': 4, 'host-a': 4, 'host-b': 4},
                'host_load_ceilings': {'host-primary': 12, 'host-a': 12, 'host-b': 12},
                'worker_placement': {
                    'order': ['host-primary', 'host-a', 'host-b'],
                    'load_sensor': str(sensor),
                    'recent_file': str(tmp_path / 'recent.json'),
                    'repos': {},
                },
            }
            if local_host is not None:
                cfg['local_host'] = local_host
            env = {'FLEET_PULL_CONFIG': str(pull), 'WORKER_PLACEMENT_COUNT_WORKERS': '0'}
            with mock.patch.dict(os.environ, env):
                return wp.pick_host(cfg, None, agent=agent)

    def test_copilot_only_places_on_copilot_hosts(self):
        # host-a has lower load than host-b, but only host-b is in copilot_hosts.
        res = self._run_pick({'copilot_hosts': ['Host-B']}, agent='copilot')
        self.assertTrue(res.get('ok'), res)
        self.assertEqual(res.get('host'), 'host-b')

    def test_copilot_fails_closed_when_missing_empty_or_unmatched(self):
        for pull in (None, {}, {'copilot_hosts': []}, {'copilot_hosts': ['other-host']}):
            with self.subTest(pull=pull):
                res = self._run_pick(pull, agent='copilot')
                self.assertFalse(res.get('ok'), res)
                self.assertIn('copilot_hosts', res.get('reason', ''))

    def test_grok_places_only_on_grok_hosts_and_refuses_explicit_empty_list(self):
        res = self._run_pick({'grok_hosts': ['Host-B']}, agent='grok')
        self.assertTrue(res.get('ok'), res)
        self.assertEqual(res.get('host'), 'host-b')

        # Explicit empty grok_hosts: [] refuses even when local_host is configured, matching usage-gate.py (#2374).
        for local in ('host-primary', None):
            with self.subTest(local_host=local):
                res_empty = self._run_pick({'grok_hosts': []}, agent='grok', local_host=local)
                self.assertFalse(res_empty.get('ok'), res_empty)
                self.assertIn('grok_hosts', res_empty.get('reason', ''))

        # Absent grok_hosts key falls back to local_host only.
        res_absent = self._run_pick({}, agent='grok', local_host='host-primary')
        self.assertTrue(res_absent.get('ok'), res_absent)
        self.assertEqual(res_absent.get('host'), 'host-primary')

    def test_builder_with_no_agent_places_on_non_grok_host_so_startup_picks_fallback(self):
        # host-primary is over ceiling and is the only grok host; host-a (not in grok_hosts) still wins placement.
        loads = (
            'printf "host-primary cores=8 load=15.0 15.0 15.0\\n"\n'
            'printf "host-a cores=8 load=0.5 0.5 0.5\\n"\n'
        )
        res = self._run_pick({'grok_hosts': ['host-primary']}, agent=None, loads=loads)
        self.assertTrue(res.get('ok'), res)
        self.assertEqual(res.get('host'), 'host-a')


class ForcedHostOverload(unittest.TestCase):
    """#2505: a forced host over twice its limit is marked so --force-host alone cannot start there."""

    def _check(self, loads, spec_text=None, extra=None):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sensor = tmp_path / 'load.sh'
            sensor.write_text('#!/usr/bin/env bash\n' + ''.join(
                'printf "%s cores=8 load=%s %s %s\\n"\n' % (h, v, v, v) for h, v in loads.items()))
            cfg = {
                'local_host': 'host-primary',
                'host_caps': {'host-primary': 4, 'host-a': 4, 'host-b': 4},
                'host_load_ceilings': {'host-primary': 12, 'host-a': 8, 'host-b': 8},
                'worker_placement': {
                    'order': ['host-primary', 'host-a', 'host-b'],
                    'load_sensor': str(sensor),
                    'recent_file': str(tmp_path / 'recent.json'),
                    'repos': {},
                },
            }
            cfg.update(extra or {})
            spec_path = None
            if spec_text is not None:
                spec_path = tmp_path / 'spec.md'
                spec_path.write_text(spec_text)
            with mock.patch.dict(os.environ, {'WORKER_PLACEMENT_COUNT_WORKERS': '0'}):
                return wp.check_host(cfg, 'host-a', spec_path)

    def test_a_heavy_job_refusal_keeps_its_own_reason_over_twice_the_limit(self):
        from unittest import mock
        refusal = {'ok': False, 'host': 'host-a', 'reason': 'heavy job', 'heavy_rule': True}
        with mock.patch.object(wp, 'judge_host', return_value=dict(refusal)):
            res = self._check({'host-primary': 4.0, 'host-a': 20.0, 'host-b': 1.0})
        self.assertNotIn('over_double', res)
        self.assertEqual(wp.format_check_line(res), wp.format_check_line(refusal))

    def test_load_20_on_limit_8_is_over_double_and_names_the_least_loaded_host(self):
        res = self._check({'host-primary': 4.0, 'host-a': 20.0, 'host-b': 1.0})
        self.assertFalse(res['ok'])
        self.assertTrue(res.get('over_double'))
        self.assertEqual(res.get('least_loaded'), 'host-b')
        self.assertIn('over twice', wp.format_check_line(res))
        self.assertIn('host-b', wp.format_check_line(res))

    def test_load_just_over_the_limit_is_not_over_double(self):
        res = self._check({'host-primary': 4.0, 'host-a': 9.0, 'host-b': 1.0})
        self.assertFalse(res['ok'])
        self.assertFalse(res.get('over_double', False))

    def test_exactly_twice_the_limit_is_not_over_double(self):
        res = self._check({'host-primary': 4.0, 'host-a': 16.0, 'host-b': 1.0})
        self.assertFalse(res.get('over_double', False))

    def test_every_host_over_still_names_the_least_loaded_one(self):
        res = self._check({'host-primary': 30.0, 'host-a': 20.0, 'host-b': 10.0})
        self.assertTrue(res.get('over_double'))
        self.assertEqual(res.get('least_loaded'), 'host-b')

    def test_refusal_names_the_lowest_1_minute_load_even_when_pick_host_prefers_another(self):
        # Review FAIL: the refusal reused pick_host's alternative, ranked by worker share and 5 minute load.
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sensor = tmp_path / 'load.sh'
            sensor.write_text('#!/usr/bin/env bash\n'
                              'printf "host-primary cores=8 load=20.0 20.0 20.0\\n"\n'
                              'printf "host-a cores=8 load=20.0 20.0 20.0\\n"\n'
                              'printf "host-b cores=8 load=3.0 0.5 0.5\\n"\n'
                              'printf "host-c cores=8 load=1.0 6.0 6.0\\n"\n')
            cfg = {
                'local_host': 'host-primary',
                'host_caps': {'host-primary': 4, 'host-a': 4, 'host-b': 4, 'host-c': 4},
                'host_load_ceilings': {'host-primary': 12, 'host-a': 8, 'host-b': 8, 'host-c': 8},
                'worker_placement': {'order': ['host-primary', 'host-a', 'host-b', 'host-c'],
                                     'load_sensor': str(sensor), 'recent_file': str(tmp_path / 'recent.json'),
                                     'repos': {}},
            }
            with mock.patch.dict(os.environ, {'WORKER_PLACEMENT_COUNT_WORKERS': '0'}):
                self.assertEqual(wp.pick_host(cfg, None).get('host'), 'host-b')
                res = wp.check_host(cfg, 'host-a', None)
        self.assertTrue(res.get('over_double'))
        self.assertEqual(res.get('least_loaded'), 'host-c')
        self.assertIn('least loaded host: host-c', wp.format_check_line(res))

    def test_a_failed_second_sensor_read_keeps_the_mark(self):
        # The least loaded host takes one more sensor read. Its failure must not drop over_double.
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sensor = tmp_path / 'load.sh'
            count = tmp_path / 'count'
            sensor.write_text('#!/usr/bin/env bash\n'
                              'n=$(( $(cat "%s" 2>/dev/null || echo 0) + 1 )); echo "$n" >"%s"\n'
                              '[ "$n" -le 2 ] || exit 1\n'
                              'printf "host-primary cores=8 load=30.0 30.0 30.0\\n"\n'
                              'printf "host-a cores=8 load=20.0 20.0 20.0\\n"\n'
                              'printf "host-b cores=8 load=10.0 10.0 10.0\\n"\n' % (count, count))
            cfg = {
                'local_host': 'host-primary',
                'host_caps': {'host-primary': 4, 'host-a': 4, 'host-b': 4},
                'host_load_ceilings': {'host-primary': 12, 'host-a': 8, 'host-b': 8},
                'worker_placement': {'order': ['host-primary', 'host-a', 'host-b'], 'load_sensor': str(sensor),
                                     'recent_file': str(tmp_path / 'recent.json'), 'repos': {}},
            }
            with mock.patch.dict(os.environ, {'WORKER_PLACEMENT_COUNT_WORKERS': '0'}):
                res = wp.check_host(cfg, 'host-a', None)
            self.assertEqual(count.read_text().strip(), '3')
        self.assertFalse(res['ok'])
        self.assertTrue(res.get('over_double'))

    def test_an_early_refusal_still_reads_the_load(self):
        # A browser_hosts refusal returns before the load rule; --force-host lifts it, so the 2x mark must still be set.
        res = self._check({'host-primary': 4.0, 'host-a': 20.0, 'host-b': 1.0},
                          spec_text='Worker role: qa-sdet\nRefs o/r#1\n', extra={'browser_hosts': ['host-b']})
        self.assertFalse(res['ok'])
        self.assertTrue(res.get('over_double'))


class LiveCheckServerGate(unittest.TestCase):
    """#2504: a qa-sdet browser verifier needs a live_check_server entry. A release-manager start does not."""

    REASON = 'no live_check_server config for o/r in script/ship.local.json'

    def pick(self, spec_text, ship):
        import json
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sensor = tmp_path / 'load.sh'
            sensor.write_text('#!/usr/bin/env bash\nprintf "host-a cores=8 load=0.2 0.2 0.2\\n"\n')
            ship_path = tmp_path / 'ship.local.json'
            ship_path.write_text(json.dumps(ship))
            spec_path = tmp_path / 'spec.md'
            spec_path.write_text(spec_text)
            cfg = {
                'local_host': 'host-a',
                'host_caps': {'host-a': 4},
                'host_load_ceilings': {'host-a': 8},
                'worker_placement': {
                    'order': ['host-a'],
                    'load_sensor': str(sensor),
                    'recent_file': str(tmp_path / 'recent.json'),
                    'repos': {},
                },
            }
            env = {'WORKER_PLACEMENT_SHIP_LOCAL': str(ship_path), 'WORKER_PLACEMENT_COUNT_WORKERS': '0'}
            with mock.patch.dict(os.environ, env):
                picked = wp.pick_host(cfg, spec_path)
                checked = wp.check_host(cfg, 'host-a', spec_path)
            return picked, checked

    def test_an_entry_for_the_repo_places_the_verifier(self):
        spec = 'Worker role: qa-sdet\nRefs o/r#1\n'
        for ship in (
            {'live_check_server': {'o/r': {'dir': '/tmp/app'}}},
            {'live_check_server': {'r': {'dir': '/tmp/app'}}},
            {'live_check_server': {'default': {'dir': '/tmp/app'}}},
        ):
            picked, checked = self.pick(spec, ship)
            self.assertTrue(picked.get('ok'), (ship, picked))
            self.assertEqual(picked.get('host'), 'host-a')
            self.assertTrue(checked.get('ok'), (ship, checked))

    def test_no_entry_refuses_with_the_live_check_reason(self):
        spec = 'Worker role: qa-sdet\nRefs o/r#1\n'
        ship = {'live_check_server': {'other/app': {'dir': '/tmp/other'}}}
        picked, checked = self.pick(spec, ship)
        self.assertFalse(picked.get('ok'), picked)
        self.assertEqual(picked.get('reason'), self.REASON)
        self.assertNotIn('heavy_rule', picked)
        self.assertEqual(wp.format_line(picked), 'worker-placement: refused (%s)' % self.REASON)
        self.assertFalse(checked.get('ok'), checked)
        self.assertEqual(checked.get('reason'), self.REASON)

    def test_browser_no_without_an_entry_is_still_placed(self):
        spec = 'Worker role: qa-sdet\nRefs o/r#1\nBrowser: no\n\n## Acceptance\n'
        picked, checked = self.pick(spec, {'live_check_server': {}})
        self.assertTrue(picked.get('ok'), picked)
        self.assertTrue(checked.get('ok'), checked)

    def test_a_release_manager_without_an_entry_is_still_placed(self):
        spec = 'Worker role: release-manager\nRefs o/r#1\n'
        ship = {'live_check_server': {}}
        picked, checked = self.pick(spec, ship)
        self.assertTrue(picked.get('ok'), picked)
        self.assertEqual(picked.get('host'), 'host-a')
        self.assertTrue(checked.get('ok'), checked)


class AndroidHostsRouting(unittest.TestCase):
    """#2512: an Android start routes only to an android_hosts host, never to ios_hosts. iOS is unchanged."""

    def _run(self, spec_text, extra):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sensor = tmp_path / 'load.sh'
            sensor.write_text('#!/usr/bin/env bash\n'
                              'printf "host-a cores=8 load=0.2 0.2 0.2\\n"\n'
                              'printf "host-b cores=8 load=0.2 0.2 0.2\\n"\n'
                              'printf "host-c cores=8 load=0.2 0.2 0.2\\n"\n')
            cfg = {
                'local_host': 'host-c',
                'host_caps': {'host-a': 4, 'host-b': 4, 'host-c': 4},
                'host_load_ceilings': {'host-a': 8, 'host-b': 8, 'host-c': 8},
                'worker_placement': {
                    'order': ['host-a', 'host-b', 'host-c'],
                    'load_sensor': str(sensor),
                    'recent_file': str(tmp_path / 'recent.json'),
                    'repos': {},
                },
            }
            cfg.update(extra)
            spec_path = tmp_path / 'spec.md'
            spec_path.write_text(spec_text)
            env = {'WORKER_PLACEMENT_SHIP_LOCAL': str(tmp_path / 'none.json'), 'WORKER_PLACEMENT_COUNT_WORKERS': '0'}
            with mock.patch.dict(os.environ, env):
                picked = wp.pick_host(cfg, spec_path)
                checked_b = wp.check_host(cfg, 'host-b', spec_path)
                checked_a = wp.check_host(cfg, 'host-a', spec_path)
            return picked, checked_a, checked_b

    ANDROID = 'Worker role: fullstack-dev\nRefs o/r#1\nAndroid: yes\n'
    IOS = 'Worker role: qa-sdet\nRefs o/r#1\nSimulator: yes\n'

    def test_an_android_start_routes_only_to_an_android_host(self):
        picked, checked_a, checked_b = self._run(self.ANDROID, {'ios_hosts': ['host-a'], 'android_hosts': ['host-b']})
        self.assertEqual(picked['host'], 'host-b')
        self.assertFalse(checked_a['ok'])
        self.assertIn('android_hosts', checked_a['reason'])
        self.assertTrue(checked_b['ok'])

    def test_an_absent_android_hosts_key_holds_the_start_and_never_uses_ios_hosts(self):
        picked, checked_a, _ = self._run(self.ANDROID, {'ios_hosts': ['host-a']})
        self.assertFalse(picked['ok'])
        self.assertIn('android_hosts', picked['reason'])
        self.assertNotIn('ios_hosts', picked['reason'])
        self.assertFalse(checked_a['ok'])
        self.assertIn('android_hosts', checked_a['reason'])

    def test_an_empty_android_hosts_list_holds_the_start(self):
        picked, _, _ = self._run(self.ANDROID, {'ios_hosts': ['host-a'], 'android_hosts': []})
        self.assertFalse(picked['ok'])
        self.assertIn('android_hosts', picked['reason'])

    def test_an_unreadable_brief_counts_as_android(self):
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            spec_path = Path(tmp) / 'spec.md'
            spec_path.write_text(self.ANDROID)
            with mock.patch.object(Path, 'read_text', side_effect=OSError('denied')):
                self.assertTrue(wp.needs_android(spec_path))

    def test_an_ios_start_still_routes_only_to_ios_hosts_without_android_hosts(self):
        picked, checked_a, checked_b = self._run(self.IOS, {'ios_hosts': ['host-a']})
        self.assertEqual(picked['host'], 'host-a')
        self.assertTrue(checked_a['ok'])
        self.assertFalse(checked_b['ok'])
        self.assertIn('ios_hosts', checked_b['reason'])


if __name__ == '__main__':
    unittest.main()
