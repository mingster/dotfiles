"""worker-placement.py needs_browser_host (#2345): only a qa-sdet brief's header `Browser: no` lifts the browser rule."""
import importlib.util
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location('worker_placement', Path(__file__).parent.parent / 'worker-placement.py')
wp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wp)


def setUpModule():
    """Pin HOME: placement on the local host reads ~/orca/workspaces/*/_checks.lock and ~/.cache/heavy-gate (#2885)."""
    import os
    from unittest import mock

    home = tempfile.TemporaryDirectory()
    unittest.addModuleCleanup(home.cleanup)
    patcher = mock.patch.dict(os.environ, {'HOME': home.name})
    patcher.start()
    unittest.addModuleCleanup(patcher.stop)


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
    """#2374: worker-placement.py filters grok_hosts consistently with usage-gate.py."""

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


class IosReleaseHostsRouting(unittest.TestCase):
    """#2851: an iOS release starts only on an ios_release_hosts host, the one holding the distribution certificate."""

    _run = AndroidHostsRouting._run
    RELEASE = 'Worker role: release-manager\nRefs o/r#1\n\n1. Run `bun bin/ios-publish.ts --apply`.\n'

    def test_each_release_marker_routes_to_the_signing_host(self):
        stamp = 'Worker role: release-manager\n'
        for text in (
            self.RELEASE,
            stamp + 'bash bin/ios-testflight.sh\n',
            stamp + 'bash bin/ios-consumer-testflight.sh\n',
            stamp + 'xcodebuild -scheme App archive\n',
            'Run bin/ios-testflight.sh\n',
            'Worker role: fullstack-dev\nHost role: ios-release\n',
        ):
            picked, checked_a, checked_b = self._run(text, {'ios_hosts': ['host-a'], 'ios_release_hosts': ['Host-B']})
            self.assertEqual(picked.get('host'), 'host-b', text)
            self.assertFalse(checked_a['ok'], text)
            self.assertIn('ios_release_hosts: Host-B', checked_a['reason'])
            self.assertTrue(checked_b['ok'], text)

    def test_other_briefs_are_unaffected(self):
        for text in (
            'Worker role: release-manager\nRefs o/r#1\nDeploy web to production.\n',
            'Worker role: fullstack-dev\nRefs o/r#1\nFix `bin/ios-testflight.sh` and `bin/ios-publish.ts`.\n',
            'Worker role: qa-sdet\nRefs o/r#1\nThe PR changes bin/ios-publish.ts.\n',
            'Worker role: fullstack-dev\nDetect an explicit `Host role: ios-release` line.\n',
        ):
            picked, checked_a, _ = self._run(text, {'ios_release_hosts': ['host-b']})
            self.assertEqual(picked.get('host'), 'host-a', text)
            self.assertTrue(checked_a['ok'], text)

    def test_without_the_key_placement_uses_ios_hosts_and_a_chosen_host_is_not_refused(self):
        for extra in ({}, {'ios_release_hosts': []}):
            picked, checked_a, _ = self._run(self.RELEASE, {'ios_hosts': ['host-b'], **extra})
            self.assertEqual(picked.get('host'), 'host-b')
            self.assertTrue(checked_a['ok'])

    def test_without_either_list_placement_is_unchanged(self):
        for extra in ({}, {'ios_hosts': []}, {'ios_hosts': ['host-gone']}):
            picked, checked_a, _ = self._run(self.RELEASE, extra)
            self.assertEqual(picked.get('host'), 'host-a')
            self.assertTrue(checked_a['ok'])

    def test_the_ios_hosts_fallback_never_empties_browser_hosts(self):
        picked, _, _ = self._run(self.RELEASE, {'ios_hosts': ['host-a'], 'browser_hosts': ['host-b']})
        self.assertEqual(picked.get('host'), 'host-b')

    def test_no_eligible_signing_host_holds_the_start_and_names_the_list(self):
        picked, _, _ = self._run(self.RELEASE, {'ios_release_hosts': ['host-gone']})
        self.assertFalse(picked['ok'])
        self.assertIn('ios_release_hosts: host-gone', picked['reason'])

    def test_a_signing_host_outside_browser_hosts_is_held_naming_both_lists(self):
        picked, checked_a, checked_b = self._run(self.RELEASE, {'browser_hosts': ['host-a'], 'ios_release_hosts': ['host-b']})
        self.assertFalse(picked['ok'])
        self.assertIn('browser_hosts and ios_release_hosts: host-b', picked['reason'])
        self.assertIn('ios_release_hosts', checked_a['reason'])
        self.assertIn('browser_hosts', checked_b['reason'])

    def test_the_refusal_is_not_hidden_by_a_load_over_twice_the_limit(self):
        _, checked_a, _ = self._run(self.RELEASE, {'host_load_ceilings': {'host-a': 0.05, 'host-b': 8, 'host-c': 8},
                                                   'ios_release_hosts': ['host-b']})
        self.assertIn('ios_release_hosts: host-b', wp.format_check_line(checked_a))


class JobWeightClassification(unittest.TestCase):
    """#2671: heavy weight is a routing axis beside `Heavy: yes`. A command counts where a command starts."""

    def heavy(self, text, role=None, tier=None):
        return wp.classify_job_weight(text, role, tier) == 'heavy'

    def test_android_gradle_xcode_simulator_and_playwright_commands_are_heavy(self):
        for text in (
            'Worker role: fullstack-dev\n\n## Verify\n./gradlew assembleDebug\n',
            '## Verify\n- `cd android && ./gradlew test`\n',
            '## Verify\n$ android/gradlew lint\n',
            'Verify: xcodebuild -scheme App test\n',
            'Worker role: qa-sdet\nSimulator: yes\n',
            'Worker role: fullstack-dev\nAndroid: yes\n',
            'Worker role: fullstack-dev\nHeavy: yes\n',
            '## Verify\nbunx playwright test e2e/\n',
            '## Allowed files\n- `android/app/build.gradle`\n',
        ):
            self.assertTrue(self.heavy(text), text)

    def test_size_l_and_strong_make_only_a_builder_heavy(self):
        self.assertTrue(self.heavy('Worker role: fullstack-dev\nSize: L\n'))
        self.assertTrue(self.heavy('Worker role: fullstack-dev\nLabels: size:L\n'))
        self.assertTrue(self.heavy('Worker role: fullstack-dev\n', tier='strong'))
        self.assertTrue(self.heavy('Fix it.\n', role='fullstack-dev', tier='strong'))
        self.assertFalse(self.heavy('Worker role: qa-sdet\nSize: L\n'))
        self.assertFalse(self.heavy('Worker role: architect-pm\n', tier='strong'))
        self.assertFalse(self.heavy('Worker role: fullstack-dev\nSize: M\n', tier='medium'))

    def test_prose_mentions_and_missing_briefs_stay_light(self):
        for text in (
            None,
            '',
            'Worker role: fullstack-dev\nFix a typo in the README.\n',
            'Do not run gradlew or xcodebuild here; the Playwright regression runs later.\n',
            'The brief may say `Simulator: yes` for a simulator run.\n',
            'Keep android/ untouched.\n',
        ):
            self.assertFalse(self.heavy(text), text)
        self.assertEqual(wp.spec_weight(None), 'light')
        self.assertEqual(wp.spec_weight(Path('/nonexistent/brief.md')), 'light')

    def test_heavy_weight_refusal_tokens(self):
        self.assertEqual(wp.heavy_weight_refusal(15.0, 20, False), 'heavy_load(15.0/20 cores)')
        self.assertEqual(wp.heavy_weight_refusal(5.0, 8, False), 'heavy_small_host(cores=8,load=5.0)')
        self.assertEqual(wp.heavy_weight_refusal(1.0, 8, True), 'heavy_lock')
        self.assertIsNone(wp.heavy_weight_refusal(4.0, 8, False))
        self.assertIsNone(wp.heavy_weight_refusal(10.0, 14, True))  # a big host only has the per core guard here
        self.assertEqual(wp.heavy_weight_refusal(0.0, 0, False), 'heavy_load(0.0/0 cores)')


class LightHeavyRouting(unittest.TestCase):
    """#2671: a fleet sends heavy builds to big hosts and keeps the small one for light work."""

    GRADLE = 'Worker role: fullstack-dev\nRefs o/r#1\n\n## Verify\n./gradlew assembleDebug\n'
    LIGHT = 'Worker role: fullstack-dev\nRefs o/r#1\n\nFix a typo in the README.\n'
    CALM = {'host-big': 2.0, 'host-mid': 2.0, 'host-ten': 1.5, 'host-small': 0.4}
    CORES = {'host-big': 20, 'host-mid': 14, 'host-ten': 10, 'host-small': 8}

    def _run(self, spec_text, loads=None, caps=None, heavy_claims=(), on=None, then_on=None):
        import json
        import os
        import time
        from unittest import mock

        loads = dict(self.CALM, **(loads or {}))
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sensor = tmp_path / 'load.sh'
            sensor.write_text('#!/usr/bin/env bash\n' + ''.join(
                'printf "%s cores=%d load=%s %s %s\\n"\n' % (h, self.CORES[h], v, v, v) for h, v in loads.items()))
            recent = tmp_path / 'recent.json'
            recent.write_text(json.dumps({'starts': [
                {'host': h, 'at': time.time(), 'id': 'c%d' % i, 'heavy': True} for i, h in enumerate(heavy_claims)]}))
            cfg = {
                'local_host': 'coordinator',
                'host_caps': dict({'host-big': 9, 'host-mid': 7, 'host-ten': 3, 'host-small': 4}, **(caps or {})),
                'host_load_ceilings': {'host-big': 18, 'host-mid': 14, 'host-ten': 10, 'host-small': 8},
                'worker_placement': {
                    'order': ['host-big', 'host-mid', 'host-ten', 'host-small'],
                    'load_sensor': str(sensor),
                    'recent_file': str(recent),
                    'repos': {},
                },
            }
            spec_path = None
            if spec_text is not None:
                spec_path = tmp_path / 'spec.md'
                spec_path.write_text(spec_text)
            env = {'WORKER_PLACEMENT_SHIP_LOCAL': str(tmp_path / 'none.json'), 'WORKER_PLACEMENT_COUNT_WORKERS': '0'}
            with mock.patch.dict(os.environ, env):
                if on:
                    return wp.check_host(cfg, on, spec_path)
                if then_on is None:
                    return wp.pick_host(cfg, spec_path)
                # Record a start like worker-startup does, then judge the next start of the same brief.
                first = wp.pick_host(cfg, spec_path, record=True)
                second = wp.check_host(cfg, then_on, spec_path) if then_on else wp.pick_host(cfg, spec_path)
                return first, second

    def test_heavy_gradle_goes_to_a_big_host_not_the_idle_8_core_host(self):
        res = self._run(self.GRADLE)
        self.assertTrue(res['ok'], res)
        self.assertIn(res['host'], ('host-big', 'host-mid'))
        self.assertEqual(res['weight'], 'heavy')

    def test_a_light_job_takes_the_idle_8_core_host(self):
        res = self._run(self.LIGHT)
        self.assertEqual(res['host'], 'host-small')
        self.assertEqual(res['weight'], 'light')

    def test_a_missing_brief_is_light(self):
        self.assertEqual(self._run(None)['host'], 'host-small')

    def test_heavy_falls_back_to_the_small_host_only_when_no_big_host_has_room(self):
        res = self._run(self.GRADLE, loads={'host-big': 16.0, 'host-mid': 11.0, 'host-ten': 8.0})
        self.assertTrue(res['ok'], res)
        self.assertEqual(res['host'], 'host-small')

    def test_overload_refuses_a_heavy_job_everywhere_and_names_each_reason(self):
        res = self._run(self.GRADLE, loads={'host-big': 16.0, 'host-mid': 15.0, 'host-ten': 8.0, 'host-small': 5.0})
        self.assertFalse(res['ok'])
        self.assertEqual(res['refusals'], {
            'host-big': 'heavy_load(16.0/20 cores)',
            'host-mid': 'load(15.0/14.0)',
            'host-ten': 'heavy_load(8.0/10 cores)',
            'host-small': 'heavy_small_host(cores=8,load=5.0)',
        })
        line = wp.format_line(res)
        self.assertIn('host-mid=load(15.0/14.0)', line)
        self.assertIn('host-small=heavy_small_host(cores=8,load=5.0)', line)
        self.assertNotRegex(line, r'\b\w+=[0-9.]+(\s|$)')  # never a bare host=load

    def test_a_light_job_still_places_where_a_heavy_job_is_refused(self):
        res = self._run(self.LIGHT, loads={'host-big': 16.0, 'host-mid': 15.0, 'host-ten': 8.0, 'host-small': 5.0})
        self.assertEqual(res['host'], 'host-small')  # lowest load per core among hosts under their ceiling

    def test_the_small_host_running_a_heavy_job_refuses_another_with_heavy_lock(self):
        res = self._run(self.GRADLE, loads={'host-big': 16.0, 'host-mid': 11.0, 'host-ten': 8.0}, heavy_claims=('host-small',))
        self.assertFalse(res['ok'])
        self.assertEqual(res['refusals']['host-small'], 'heavy_lock')

    def test_a_recorded_heavy_build_on_the_small_host_blocks_a_second(self):
        busy = {'host-big': 16.0, 'host-mid': 11.0, 'host-ten': 8.0}
        first, second = self._run(self.GRADLE, loads=busy, then_on='')
        self.assertEqual(first['host'], 'host-small')
        self.assertFalse(second['ok'], second)
        self.assertEqual(second['refusals']['host-small'], 'heavy_lock')
        first, forced = self._run(self.GRADLE, loads=busy, then_on='host-small')
        self.assertEqual(forced['reason'], 'heavy_lock')

    def test_full_and_zero_cap_hosts_name_their_reason(self):
        res = self._run(self.LIGHT, caps={'host-big': 0, 'host-mid': 0, 'host-ten': 0, 'host-small': 0})
        self.assertFalse(res['ok'])
        self.assertEqual(set(res['refusals'].values()), {'cap0'})
        res = self._run(self.LIGHT, loads={'host-big': 20.0, 'host-mid': 20.0, 'host-ten': 20.0}, caps={'host-small': 0})
        line = wp.format_line(res)
        self.assertIn('host-big=load(20.0/18.0)', line)
        self.assertIn('host-small=cap0', line)

    def test_on_a_named_small_host_the_heavy_guard_refuses_and_light_passes(self):
        res = self._run(self.GRADLE, loads={'host-small': 5.0}, on='host-small')
        self.assertFalse(res['ok'])
        self.assertEqual(res['reason'], 'heavy_small_host(cores=8,load=5.0)')
        self.assertNotIn('heavy_rule', res)  # --force-host lifts it like a load limit
        self.assertIn('heavy_small_host', wp.format_check_line(res))
        self.assertTrue(self._run(self.LIGHT, loads={'host-small': 5.0}, on='host-small')['ok'])


class HeavySlots(unittest.TestCase):
    """#2941: a host takes no more heavy weight jobs than its own heavy gate has slots."""

    HEAVY = LightHeavyRouting.GRADLE
    LIGHT = LightHeavyRouting.LIGHT

    def setUp(self):
        import json
        import os
        from unittest import mock

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.ssh_log = self.tmp / 'ssh.log'
        self.recent = self.tmp / 'recent.json'
        sensor = self.tmp / 'load.sh'
        sensor.write_text('#!/usr/bin/env bash\n' + ''.join(
            'printf "%s cores=20 load=%s %s %s\\n"\n' % (h, v, v, v) for h, v in (('host-a', 1.0), ('host-b', 3.0), ('host-l', 1.0))))
        self.cfg = {
            'local_host': 'host-l',
            'host_caps': {'host-a': 9, 'host-b': 9},
            'host_load_ceilings': {'host-a': 18, 'host-b': 18, 'host-l': 18},
            'worker_placement': {'order': ['host-a', 'host-b'], 'load_sensor': str(sensor),
                                 'recent_file': str(self.recent), 'repos': {}},
        }
        self.config_file = self.tmp / 'config.json'
        self.config_file.write_text(json.dumps(self.cfg))
        self.ssh('echo 3')
        env = {'WORKER_PLACEMENT_SHIP_LOCAL': str(self.tmp / 'none.json'), 'WORKER_PLACEMENT_COUNT_WORKERS': '0',
               'PATH': '%s:%s' % (self.tmp / 'bin', os.environ['PATH'])}
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)

    def ssh(self, body):
        """A fake ssh that logs its arguments, then runs body."""
        path = self.tmp / 'bin/ssh'
        path.parent.mkdir(exist_ok=True)
        path.write_text('#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n%s\n' % (self.ssh_log, body))
        path.chmod(0o755)

    def claims(self, *hosts, **extra):
        import json
        import time

        rows = [{'host': h, 'at': time.time(), 'id': 'c%d' % i, 'dispatch': 'd%d' % i, 'weight': 'heavy', **extra}
                for i, h in enumerate(hosts)]
        self.recent.write_text(json.dumps({'starts': rows}))

    def spec(self, text):
        path = self.tmp / 'spec.md'
        path.write_text(text)
        return path

    def pick(self, text=HEAVY, **kwargs):
        return wp.pick_host(self.cfg, self.spec(text), **kwargs)

    def check(self, host='host-a', text=HEAVY, **kwargs):
        return wp.check_host(self.cfg, host, self.spec(text), **kwargs)

    def ssh_calls(self):
        return self.ssh_log.read_text().splitlines() if self.ssh_log.exists() else []

    def only(self, host):
        self.cfg['host_caps'] = {host: 9}

    def test_two_of_three_slots_leave_room_for_a_third(self):
        self.only('host-a')
        self.claims('host-a', 'host-a')
        self.assertEqual(self.pick().get('host'), 'host-a')
        self.assertTrue(self.check()['ok'])
        self.assertIn('BatchMode=yes', self.ssh_calls()[0])
        self.assertIn('ConnectTimeout=', self.ssh_calls()[0])

    def test_one_claim_fills_a_one_slot_host(self):
        self.only('host-a')
        self.ssh('echo 1')
        self.claims('host-a')
        self.assertEqual(self.pick()['refusals'], {'host-a': 'heavy_slots(1/1)'})
        self.assertEqual(self.check().get('reason'), 'heavy_slots(1/1)')

    def test_a_full_host_is_refused_and_the_pick_takes_another(self):
        # By worker share host-a wins (3/9 against 2/3), as the light brief shows. Only its full slots send the start away.
        self.claims('host-a', 'host-a', 'host-a', *['host-b'] * 2)
        self.cfg['host_caps'] = {'host-a': 9, 'host-b': 3}
        self.assertEqual(self.pick(self.LIGHT).get('host'), 'host-a')
        self.assertEqual(self.pick().get('host'), 'host-b')
        checked = self.check()
        self.assertFalse(checked['ok'])
        self.assertEqual(checked['reason'], 'heavy_slots(3/3)')
        self.assertNotIn('heavy_rule', checked)  # --force-host lifts it
        self.assertIn('heavy_slots(3/3)', wp.format_check_line(checked))
        self.assertTrue(self.check('host-b')['ok'])

    def test_every_host_full_defers_with_the_heavy_slots_reason_and_records_nothing(self):
        self.claims(*['host-a'] * 3, *['host-b'] * 4)
        before = self.recent.read_text()
        res = self.pick(record=True)
        self.assertFalse(res['ok'])
        self.assertIn('heavy_slots', res['reason'])
        self.assertEqual(res['refusals'], {'host-a': 'heavy_slots(3/3)', 'host-b': 'heavy_slots(4/3)'})
        self.assertIn('host-a=heavy_slots(3/3)', wp.format_line(res))
        self.assertEqual(self.recent.read_text(), before)

    def test_the_forced_check_holds_when_the_load_is_unknown(self):
        self.claims(*['host-a'] * 3)
        self.cfg['worker_placement']['load_sensor'] = str(self.tmp / 'gone.sh')
        self.assertEqual(self.check().get('reason'), 'heavy_slots(3/3)')
        del self.cfg['host_load_ceilings']['host-a']
        self.assertEqual(self.check().get('reason'), 'heavy_slots(3/3)')

    def test_a_light_brief_is_placed_on_a_full_host_without_ssh(self):
        self.only('host-a')
        self.claims(*['host-a'] * 3)
        self.assertEqual(self.pick(self.LIGHT).get('host'), 'host-a')
        self.assertTrue(self.check(text=self.LIGHT)['ok'])
        self.assertEqual(self.ssh_calls(), [])

    def test_a_host_without_a_heavy_claim_is_not_asked(self):
        self.assertTrue(self.pick()['ok'])
        self.assertTrue(self.check()['ok'])
        self.assertEqual(self.ssh_calls(), [])

    def test_a_heavy_yes_claim_takes_a_slot_too(self):
        self.only('host-a')
        self.claims(*['host-a'] * 3, heavy=True, weight=None)
        self.assertEqual(self.pick()['refusals'], {'host-a': 'heavy_slots(3/3)'})

    def test_released_and_unlisted_claims_do_not_count(self):
        import time
        from unittest import mock

        self.only('host-a')
        old = time.time() - wp.DEFAULT_RECENT_START_SECONDS - 60
        self.claims(*['host-a'] * 3, at=old)
        for known, released, ok in (({'d0', 'd1', 'd2'}, set(), False), ({'d0', 'd1', 'd2'}, {'d1'}, True),
                                    ({'d0', 'd2'}, set(), True)):
            with mock.patch.object(wp, 'live_worker_counts', return_value=({'host-a': 3}, known, released)):
                self.assertEqual(self.pick()['ok'], ok, (known, released))
                self.assertEqual(self.check()['ok'], ok, (known, released))

    def test_two_starts_at_once_cannot_both_take_the_last_slot(self):
        import json
        import subprocess
        import sys

        self.only('host-a')
        self.config_file.write_text(json.dumps(self.cfg))
        self.claims('host-a', 'host-a')
        self.ssh('sleep 0.5; echo 3')
        argv = [sys.executable, str(Path(wp.__file__)), 'pick', '--record', '--json', '--config', str(self.config_file),
                '--spec', str(self.spec(self.HEAVY))]
        runs = [subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) for _ in range(2)]
        results = [json.loads(run.communicate(timeout=60)[0]) for run in runs]
        self.assertEqual(sorted(r['ok'] for r in results), [False, True])
        self.assertIn({'host-a': 'heavy_slots(3/3)'}, [r.get('refusals') for r in results])

    def cli(self, *args):
        """Run worker-placement.py the way worker-startup.sh does. -> (exit code, JSON or None)"""
        import json
        import subprocess
        import sys

        self.config_file.write_text(json.dumps(self.cfg))
        run = subprocess.run([sys.executable, str(Path(wp.__file__)), *args, '--config', str(self.config_file)],
                             capture_output=True, text=True, timeout=60)
        return run.returncode, json.loads(run.stdout) if run.stdout.strip() else None

    def rows(self):
        import json

        return json.loads(self.recent.read_text())['starts'] if self.recent.exists() else []

    def test_a_named_host_start_records_the_claim_a_pick_would(self):
        # #2945: --on skips the pick, so check-host --record writes the claim.
        self.only('host-a')
        builder = 'Worker role: fullstack-dev\n\n# Small change\n'
        for text, tier, kind in ((self.HEAVY, None, {'weight': 'heavy'}), ('Heavy: yes\n', None, {'heavy': True}),
                                 (builder, 'strong', {'weight': 'heavy'}), (self.LIGHT, None, {})):
            extra = ['--tier', tier] if tier else []
            shapes = []
            for command in (['pick', '--json'], ['check-host', '--host', 'HOST-A']):
                self.recent.unlink(missing_ok=True)
                code, result = self.cli(*command, '--record', '--spec', str(self.spec(text)), *extra)
                self.assertEqual(code, 0, result)
                (row,) = self.rows()
                self.assertEqual(row.pop('id'), result['claim'])
                row.pop('at')
                shapes.append(row)
            self.assertEqual(shapes, [{'host': 'host-a', **kind}] * 2, text)

    def test_named_host_claims_fill_the_slots_for_the_next_pick_and_check(self):
        self.only('host-a')
        args = ('check-host', '--record', '--host', 'host-a', '--spec', str(self.spec(self.HEAVY)))
        claims = [self.cli(*args)[1]['claim'] for _ in range(3)]
        before = self.recent.read_text()
        code, refused = self.cli(*args)
        self.assertEqual((code, refused['reason']), (1, 'heavy_slots(3/3)'))
        self.assertNotIn('claim', refused)
        self.assertEqual(self.recent.read_text(), before)
        self.assertEqual(self.pick()['refusals'], {'host-a': 'heavy_slots(3/3)'})
        # A failed start gives its slot back.
        self.cli('unrecord', '--host', 'host-a', '--claim', claims[1])
        self.assertEqual([row['id'] for row in self.rows()], [claims[0], claims[2]])
        self.assertTrue(self.check()['ok'])

    def test_a_check_without_record_writes_no_claim(self):
        code, result = self.cli('check-host', '--host', 'host-a', '--spec', str(self.spec(self.HEAVY)))
        self.assertEqual(code, 0)
        self.assertNotIn('claim', result)
        self.assertEqual(self.rows(), [])

    def test_a_forced_start_records_its_claim_on_a_full_host(self):
        self.only('host-a')
        self.claims(*['host-a'] * 3)
        code, result = self.cli('record', '--host', 'HOST-A', '--spec', str(self.spec(self.HEAVY)))
        self.assertEqual((code, result['host']), (0, 'host-a'))
        self.assertEqual(self.rows()[-1]['id'], result['claim'])
        self.assertEqual(self.check()['reason'], 'heavy_slots(4/3)')

    def test_two_named_host_starts_at_once_cannot_both_take_the_last_slot(self):
        import json
        import subprocess
        import sys

        self.config_file.write_text(json.dumps(self.cfg))
        self.claims('host-a', 'host-a')
        self.ssh('sleep 0.5; echo 3')
        argv = [sys.executable, str(Path(wp.__file__)), 'check-host', '--record', '--host', 'host-a',
                '--config', str(self.config_file), '--spec', str(self.spec(self.HEAVY))]
        runs = [subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) for _ in range(2)]
        results = [json.loads(run.communicate(timeout=60)[0]) for run in runs]
        self.assertEqual(sorted(r['ok'] for r in results), [False, True])
        self.assertEqual(len(self.rows()), 3)

    def test_an_unreadable_slot_count_is_2_with_one_line_naming_the_host(self):
        import contextlib
        import io
        from unittest import mock

        self.only('host-a')
        for body in ('exec sleep 30', 'echo "usage: heavy-gate.py" >&2; echo "invalid choice" >&2; exit 2', 'exit 255',
                     'echo 0', 'echo -1', 'echo 2.5', 'echo many', 'true', 'echo 3; exit 1'):
            self.ssh(body)
            err = io.StringIO()
            with mock.patch.object(wp, 'HEAVY_SLOTS_TIMEOUT_SECONDS', 1 if 'sleep' in body else 10), \
                    contextlib.redirect_stderr(err):
                self.claims('host-a')
                one = self.check()
                lines = err.getvalue().splitlines()
                self.claims('host-a', 'host-a')
                two = self.check()
            self.assertTrue(one['ok'], body)
            self.assertEqual(len(lines), 1, (body, lines))
            self.assertIn('host-a', lines[0])
            self.assertEqual(two.get('reason'), 'heavy_slots(2/2)', body)

    def test_the_local_host_is_read_without_ssh(self):
        # HOME holds no slots.conf, so the local gate answers its default of 2.
        self.cfg['host_caps'] = {'host-l': 9}
        self.claims('host-l')
        self.assertTrue(self.check('host-l')['ok'])
        self.claims('host-l', 'host-l')
        self.assertEqual(self.check('host-l').get('reason'), 'heavy_slots(2/2)')
        self.assertEqual(self.pick()['refusals'], {'host-l': 'heavy_slots(2/2)'})
        self.assertEqual(self.ssh_calls(), [])


class LocalChecksLock(unittest.TestCase):
    """#2885: head-checks.sh runs this file while it holds ~/orca/workspaces/<repo>/_checks.lock itself."""

    CHILD = 'WORKER_PLACEMENT_TEST_UNDER_LOCK'

    def setUp(self):
        import os

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = tmp.name
        self.pid = Path(tmp.name) / 'orca/workspaces/dotfiles/_checks.lock/pid'
        self.pid.parent.mkdir(parents=True)
        self.pid.write_text(str(os.getpid()))

    def test_this_file_passes_while_head_checks_holds_the_lock(self):
        import os
        import subprocess
        import sys

        if os.environ.get(self.CHILD):
            self.skipTest('already the child run')
        child = subprocess.run([sys.executable, __file__], env={**os.environ, 'HOME': self.home, self.CHILD: '1'},
                               capture_output=True, text=True, timeout=120, check=False)
        self.assertEqual(child.returncode, 0, child.stderr)

    def test_a_held_lock_still_blocks_the_local_host(self):
        import os
        from unittest import mock

        def pick():
            return ProviderHostFiltering()._run_pick({'grok_hosts': ['host-primary']}, agent='grok')

        with mock.patch.dict(os.environ, {'HOME': self.home}):
            held = pick()
            self.pid.unlink()
            free = pick()
        self.assertFalse(held['ok'], held)
        self.assertEqual(held['refusals'], {'host-primary': 'heavy_lock'})
        self.assertTrue(free['ok'], free)
        self.assertEqual(free['host'], 'host-primary')


class UsageGateHeadroomFiltering(unittest.TestCase):
    """#2981: placement delegates Claude headroom checks to usage-gate.py in rank order."""

    def _write_claude_state(self, state_dir, host, pct, observed_at=None, resets_at=None):
        import json
        import time

        now = time.time()
        path = Path(state_dir) / 'hosts' / host.lower() / 'claude-rate-limits.json'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({
            '_written_at': int(now if observed_at is None else observed_at),
            'seven_day': {
                'used_percentage': pct,
                'resets_at': now + 86400 if resets_at is None else resets_at,
            },
        }))
        return path

    def _make_gate_stub(self, tmp_path, verdicts=None, log_path=None):
        import json

        stub = tmp_path / 'gate-stub.py'
        verdicts_json = json.dumps(verdicts or {})
        log_repr = repr(str(log_path)) if log_path is not None else 'None'
        stub.write_text(
            'import json, sys\n'
            f'verdicts = json.loads({verdicts_json!r})\n'
            f'log_path = {log_repr}\n'
            'args = sys.argv[1:]\n'
            'if log_path:\n'
            '    with open(log_path, "a", encoding="utf-8") as f:\n'
            '        f.write(json.dumps(args) + "\\n")\n'
            'host = args[args.index("--host") + 1] if "--host" in args else "__local__"\n'
            'code = verdicts.get(host, verdicts.get("*", 0))\n'
            'sys.exit(code)\n',
            encoding='utf-8',
        )
        return stub

    def _make_ssh_stub(self, tmp_path, responses, log_path):
        import json
        import stat

        stub = tmp_path / 'ssh-stub.py'
        stub.write_text(
            '#!/usr/bin/env python3\n'
            'import json, sys\n'
            f'responses = json.loads({json.dumps(responses)!r})\n'
            f'log_path = {str(log_path)!r}\n'
            'host = sys.argv[-2]\n'
            'with open(log_path, "a", encoding="utf-8") as f:\n'
            '    f.write(host + "\\n")\n'
            'rc, payload = responses[host]\n'
            'print(json.dumps(payload))\n'
            'sys.exit(rc)\n',
            encoding='utf-8',
        )
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
        return stub

    def _make_orca_stub(self, tmp_path, workers_by_host=None):
        import json
        import stat

        stub = tmp_path / 'orca-stub.py'
        stub.write_text(
            '#!/usr/bin/env python3\n'
            'import json, sys\n'
            f'workers_by_host = json.loads({json.dumps(workers_by_host or {})!r})\n'
            'args = sys.argv[1:]\n'
            'if args[:2] == ["account", "list"]:\n'
            '    print(json.dumps({"result": {"claude": {"accounts": []}}}))\n'
            '    sys.exit(0)\n'
            'if args[:2] == ["orchestration", "worker-list"]:\n'
            '    host = args[args.index("--on") + 1] if "--on" in args else "__local__"\n'
            '    rows = workers_by_host.get(host, [])\n'
            '    print(json.dumps({"ok": True, "result": {"workers": rows, "scope": {"source": "all"}}}))\n'
            '    sys.exit(0)\n'
            'sys.exit(1)\n',
            encoding='utf-8',
        )
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
        return stub

    def _make_fleet_config(self, tmp_path, loads, cores=None, local_host=None):
        import json

        cores = cores or {h: 8 for h in loads}
        sensor = tmp_path / 'load.sh'
        sensor.write_text('#!/usr/bin/env bash\n' + ''.join(
            'printf "%s cores=%d load=%s %s %s\\n"\n' % (h, cores[h], v, v, v) for h, v in loads.items()
        ))
        cfg = {
            'host_caps': {h: 4 for h in loads},
            'host_load_ceilings': {h: 12 for h in loads},
            'worker_placement': {
                'order': list(loads.keys()),
                'load_sensor': str(sensor),
                'recent_file': str(tmp_path / 'recent.json'),
                'repos': {},
            },
        }
        if local_host is not None:
            cfg['local_host'] = local_host
        cfg_path = tmp_path / 'fleet.json'
        cfg_path.write_text(json.dumps(cfg), encoding='utf-8')
        return cfg, cfg_path

    def _run_pick(self, loads, agent='claude', gate_stub=None, spec_text=None, local_host=None, cores=None,
                  extra_env=None):
        import contextlib
        import io
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            cfg, _ = self._make_fleet_config(tmp_path, loads, cores=cores, local_host=local_host)
            spec_path = None
            if spec_text is not None:
                spec_path = tmp_path / 'spec.md'
                spec_path.write_text(spec_text)
            env = {
                'WORKER_PLACEMENT_COUNT_WORKERS': '0',
                'WORKER_PLACEMENT_SHIP_LOCAL': str(tmp_path / 'none.json'),
            }
            if gate_stub is not None:
                env['USAGE_GATE_CLI'] = str(gate_stub)
            if extra_env:
                env.update(extra_env)
            err = io.StringIO()
            with mock.patch.dict(os.environ, env), contextlib.redirect_stderr(err):
                res = wp.pick_host(cfg, spec_path, agent=agent)
            return res, err.getvalue()

    def test_integration_blocked_remote_cached_then_pick_skips_without_second_ssh(self):
        import json
        import os
        import subprocess
        import sys
        import time

        script_dir = Path(wp.__file__).resolve().parent
        ug_py = script_dir / 'usage-gate.py'
        wp_py = script_dir / 'worker-placement.py'
        ug_cfg = script_dir / 'usage-gate.config.json'
        now = time.time()
        fut = now + 86400

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            state = tmp_path / 'ug-state'
            home = tmp_path / 'home'
            home.mkdir()
            ssh_log = tmp_path / 'ssh.log'
            ssh_stub = self._make_ssh_stub(tmp_path, {
                'host-a': (3, {
                    'provider': 'claude',
                    'verdict': 'blocked',
                    'reason': 'weekly ceiling',
                    'weekly_used': 100.0,
                    'ceiling': 99.0,
                    'reserve': 0.0,
                    'resets_at': fut,
                    'reading_age_min': 0.5,
                }),
                'host-b': (0, {
                    'provider': 'claude',
                    'verdict': 'allowed',
                    'weekly_used': 20.0,
                    'ceiling': 99.0,
                    'reserve': 0.0,
                    'resets_at': fut,
                    'reading_age_min': 0.5,
                }),
            }, ssh_log)
            orca_stub = self._make_orca_stub(tmp_path)
            _, cfg_path = self._make_fleet_config(tmp_path, {'host-a': 0.5, 'host-b': 3.0})
            env = {
                **os.environ,
                'HOME': str(home),
                'USAGE_GATE_STATE': str(state),
                'USAGE_GATE_CONFIG': str(ug_cfg),
                'USAGE_GATE_SSH': str(ssh_stub),
                'USAGE_GATE_ORCA': str(orca_stub),
                'WORKER_PLACEMENT_COUNT_WORKERS': '0',
                'WORKER_PLACEMENT_SHIP_LOCAL': str(tmp_path / 'none.json'),
            }

            check = subprocess.run(
                [sys.executable, str(ug_py), 'check', '--provider', 'claude', '--host', 'host-a'],
                capture_output=True, text=True, env=env, timeout=30, check=False,
            )
            self.assertEqual(check.returncode, 3, check.stderr + check.stdout)
            cache = state / 'hosts' / 'host-a' / 'claude-rate-limits.json'
            self.assertTrue(cache.is_file(), 'blocked remote reading must be cached')

            pick = subprocess.run(
                [sys.executable, str(wp_py), 'pick', '--json', '--agent', 'claude', '--config', str(cfg_path)],
                capture_output=True, text=True, env=env, timeout=30, check=False,
            )
            self.assertEqual(pick.returncode, 0, pick.stderr + pick.stdout)
            self.assertEqual(json.loads(pick.stdout).get('host'), 'host-b')
            self.assertIn('skip host-a (claude usage gate: blocked)', pick.stderr)

            ssh_calls = ssh_log.read_text(encoding='utf-8').splitlines()
            self.assertEqual(ssh_calls.count('host-a'), 1, ssh_calls)

    def test_integration_reserve_blocks_host_under_ceiling(self):
        import json
        import os
        import subprocess
        import sys

        script_dir = Path(wp.__file__).resolve().parent
        wp_py = script_dir / 'worker-placement.py'
        ug_cfg = script_dir / 'usage-gate.config.json'

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            state = tmp_path / 'ug-state'
            home = tmp_path / 'home'
            home.mkdir()
            self._write_claude_state(state, 'host-a', 97.0)
            self._write_claude_state(state, 'host-b', 20.0)
            strong_worker = {
                'agent': 'claude',
                'liveness': 'live',
                'terminalState': 'active',
                'dispatchStatus': 'running',
                'state': 'running',
                'model': 'claude-opus-5-5',
            }
            orca_stub = self._make_orca_stub(tmp_path, {'host-a': [strong_worker, strong_worker]})
            _, cfg_path = self._make_fleet_config(tmp_path, {'host-a': 0.5, 'host-b': 3.0})
            env = {
                **os.environ,
                'HOME': str(home),
                'USAGE_GATE_STATE': str(state),
                'USAGE_GATE_CONFIG': str(ug_cfg),
                'USAGE_GATE_SSH': '',
                'USAGE_GATE_ORCA': str(orca_stub),
                'WORKER_PLACEMENT_COUNT_WORKERS': '0',
                'WORKER_PLACEMENT_SHIP_LOCAL': str(tmp_path / 'none.json'),
            }
            pick = subprocess.run(
                [sys.executable, str(wp_py), 'pick', '--json', '--agent', 'claude', '--config', str(cfg_path)],
                capture_output=True, text=True, env=env, timeout=30, check=False,
            )
            self.assertEqual(pick.returncode, 0, pick.stderr + pick.stdout)
            self.assertEqual(json.loads(pick.stdout).get('host'), 'host-b')
            self.assertIn('skip host-a (claude usage gate: blocked)', pick.stderr)

    def test_local_host_checked_without_host_flag_and_remote_with_host_flag(self):
        import json

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            log_path = tmp_path / 'gate.log'
            stub = self._make_gate_stub(tmp_path, {'__local__': 3, 'host-remote': 0}, log_path=log_path)
            res, err = self._run_pick(
                {'host-local': 0.4, 'host-remote': 3.5},
                agent='claude',
                gate_stub=stub,
                local_host='host-local',
            )
            calls = [json.loads(line) for line in log_path.read_text(encoding='utf-8').splitlines()]
        self.assertTrue(res.get('ok'), res)
        self.assertEqual(res.get('host'), 'host-remote')
        self.assertIn('skip host-local (claude usage gate: blocked)', err)
        self.assertEqual(calls, [
            ['check', '--provider', 'claude'],
            ['check', '--provider', 'claude', '--host', 'host-remote'],
        ])

    def test_all_blocked_and_all_unknown_fail_closed(self):
        for code, label in ((3, 'blocked'), (4, 'unknown')):
            with self.subTest(code=code), tempfile.TemporaryDirectory() as tmp:
                stub = self._make_gate_stub(Path(tmp), {'*': code})
                res, err = self._run_pick({'host-a': 0.5, 'host-b': 3.0}, agent='claude', gate_stub=stub)
                self.assertFalse(res.get('ok'), res)
                self.assertTrue(res.get('claude_blocked'), res)
                self.assertIn(f'skip host-a (claude usage gate: {label})', err)
                self.assertIn('all pools cooled down, exhausted, or unreadable', res.get('reason', ''))

    def test_timeout_skips_first_host_and_moves_to_next(self):
        import subprocess
        from unittest import mock

        real_run = subprocess.run

        def fake_run(cmd, *args, **kwargs):
            if isinstance(cmd, (list, tuple)) and 'check' in cmd and '--provider' in cmd:
                if '--host' in cmd and cmd[cmd.index('--host') + 1] == 'host-a':
                    raise subprocess.TimeoutExpired(cmd, kwargs.get('timeout'))
                return mock.Mock(returncode=0)
            return real_run(cmd, *args, **kwargs)

        with mock.patch.object(wp.subprocess, 'run', side_effect=fake_run):
            res, err = self._run_pick({'host-a': 0.5, 'host-b': 3.0}, agent='claude')
        self.assertTrue(res.get('ok'), res)
        self.assertEqual(res.get('host'), 'host-b')
        self.assertIn('skip host-a (claude usage gate: unknown)', err)

    def test_broken_gate_exit_1_warns_once_and_keeps_load_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / 'gate.log'
            stub = self._make_gate_stub(Path(tmp), {'*': 1}, log_path=log_path)
            res, err = self._run_pick({'host-a': 0.5, 'host-b': 3.0}, agent='claude', gate_stub=stub)
            calls = log_path.read_text(encoding='utf-8').splitlines()
        self.assertTrue(res.get('ok'), res)
        self.assertEqual(res.get('host'), 'host-a')
        self.assertEqual(len(calls), 1, calls)
        warnings = [line for line in err.splitlines() if 'worker-placement: warning:' in line]
        self.assertEqual(len(warnings), 1, err)

    def test_no_gate_call_for_other_agents_no_agent_or_single_candidate(self):
        import json

        cases = [
            ('grok', {'host-a': 0.5, 'host-b': 3.0}),
            ('antigravity', {'host-a': 0.5, 'host-b': 3.0}),
            (None, {'host-a': 0.5, 'host-b': 3.0}),
            ('claude', {'host-a': 0.5}),
        ]
        for agent, loads in cases:
            with self.subTest(agent=agent, hosts=list(loads)), tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                log_path = tmp_path / 'gate.log'
                stub = self._make_gate_stub(tmp_path, {'*': 3}, log_path=log_path)
                pull_cfg = tmp_path / 'fleet-pull.json'
                pull_cfg.write_text(json.dumps({'grok_hosts': list(loads)}), encoding='utf-8')
                res, err = self._run_pick(
                    loads,
                    agent=agent,
                    gate_stub=stub,
                    extra_env={
                        'FLEET_PULL_CONFIG': str(pull_cfg),
                        'AGY_UNAVAILABLE_STATE': str(tmp_path / 'agy-unavailable.json'),
                    },
                )
                self.assertTrue(res.get('ok'), res)
                self.assertEqual(res.get('host'), 'host-a')
                self.assertFalse(log_path.exists(), f'gate should not run for agent={agent} hosts={list(loads)}')
                self.assertNotIn('usage gate', err)

    def test_heavy_weight_tries_big_host_before_small_host(self):
        import json

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            log_path = tmp_path / 'gate.log'
            stub = self._make_gate_stub(tmp_path, {'host-big': 3, 'host-small': 0}, log_path=log_path)
            res, _ = self._run_pick(
                {'host-big': 1.0, 'host-small': 1.0},
                agent='claude',
                gate_stub=stub,
                spec_text=LightHeavyRouting.GRADLE,
                cores={'host-big': 20, 'host-small': 8},
            )
            calls = [json.loads(line) for line in log_path.read_text(encoding='utf-8').splitlines()]
        self.assertTrue(res.get('ok'), res)
        self.assertEqual(res.get('host'), 'host-small')
        self.assertEqual(calls, [
            ['check', '--provider', 'claude', '--host', 'host-big'],
            ['check', '--provider', 'claude', '--host', 'host-small'],
        ])

    def test_slash_variant_claude_opus_calls_gate(self):
        with tempfile.TemporaryDirectory() as tmp:
            stub = self._make_gate_stub(Path(tmp), {'host-a': 3, 'host-b': 0})
            res, _ = self._run_pick({'host-a': 0.5, 'host-b': 3.0}, agent='claude/opus', gate_stub=stub)
        self.assertTrue(res.get('ok'), res)
        self.assertEqual(res.get('host'), 'host-b')


class DualSubscriptionPoolPlacement3197(unittest.TestCase):
    """#3197: dual org_uuid pool headroom preference, spend-limit failover, and fail-closed Claude placement."""

    POOL_1 = '11111111-1111-1111-1111-111111111111'
    POOL_2 = '22222222-2222-2222-2222-222222222222'

    def _write_host_cache(self, state_dir, host, pct, org_uuid, resets_at=None, observed_at=None):
        import json
        import time

        now = time.time()
        path = Path(state_dir) / 'hosts' / host.lower() / 'claude-rate-limits.json'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({
            '_written_at': int(now if observed_at is None else observed_at),
            'org_uuid': org_uuid,
            'seven_day': {
                'used_percentage': pct,
                'resets_at': now + 86400 if resets_at is None else resets_at,
            },
        }), encoding='utf-8')
        return path

    def _run_pick_cli(self, tmp_path, loads, agent, state_dir, pools_path):
        import json
        import os
        import subprocess
        import sys

        helper = UsageGateHeadroomFiltering()
        script_dir = Path(wp.__file__).resolve().parent
        wp_py = script_dir / 'worker-placement.py'
        ug_cfg = script_dir / 'usage-gate.config.json'
        orca_stub = helper._make_orca_stub(tmp_path)
        _, cfg_path = helper._make_fleet_config(tmp_path, loads)
        home = tmp_path / 'home'
        home.mkdir(exist_ok=True)
        env = {
            **os.environ,
            'HOME': str(home),
            'USAGE_GATE_STATE': str(state_dir),
            'USAGE_GATE_CONFIG': str(ug_cfg),
            'USAGE_GATE_CLAUDE_POOLS': str(pools_path),
            'USAGE_GATE_FLEET_PAUSES': str(tmp_path / 'no-fleet.json'),
            'USAGE_GATE_RUNTIME_PAUSES': str(tmp_path / 'no-runtime.json'),
            'USAGE_GATE_SSH': '',
            'USAGE_GATE_ORCA': str(orca_stub),
            'WORKER_PLACEMENT_COUNT_WORKERS': '0',
            'WORKER_PLACEMENT_SHIP_LOCAL': str(tmp_path / 'none.json'),
            'AGY_UNAVAILABLE_STATE': str(tmp_path / 'agy-unavailable.json'),
        }
        proc = subprocess.run(
            [sys.executable, str(wp_py), 'pick', '--json', '--agent', agent, '--config', str(cfg_path)],
            capture_output=True, text=True, env=env, timeout=30, check=False,
        )
        return proc.returncode, json.loads(proc.stdout), proc.stderr

    def test_prefers_healthier_org_uuid_pool_over_lower_load(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            state = tmp_path / 'ug-state'
            pools_path = tmp_path / 'claude-pool-cooldowns.json'
            # Pool 1 has lower CPU load (0.2) but less headroom (10% left).
            # Pool 2 has higher CPU load (2.5) but more headroom (44% left).
            self._write_host_cache(state, 'pool1-a', 89.0, self.POOL_1)
            self._write_host_cache(state, 'pool1-b', 89.0, self.POOL_1)
            self._write_host_cache(state, 'pool2-a', 55.0, self.POOL_2)
            rc, payload, _err = self._run_pick_cli(
                tmp_path,
                {'pool1-a': 0.2, 'pool1-b': 0.4, 'pool2-a': 2.5},
                'claude',
                state,
                pools_path,
            )
        self.assertEqual(rc, 0, payload)
        self.assertEqual(payload.get('host'), 'pool2-a')
        self.assertEqual(payload.get('org_uuid'), self.POOL_2)
        self.assertEqual(payload.get('headroom'), 44.0)

    def test_pool1_spend_limit_cooldown_routes_claude_to_pool2_and_keeps_agy_on_pool1(self):
        import json
        import time

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            state = tmp_path / 'ug-state'
            pools_path = tmp_path / 'claude-pool-cooldowns.json'
            self._write_host_cache(state, 'pool1-a', 20.0, self.POOL_1)
            self._write_host_cache(state, 'pool1-b', 20.0, self.POOL_1)
            self._write_host_cache(state, 'pool2-a', 55.0, self.POOL_2)
            pools_path.write_text(json.dumps({
                'schema': 1,
                'pools': {
                    self.POOL_1: {
                        'until': time.time() + 3600,
                        'reason': 'monthly spend limit',
                    },
                },
            }), encoding='utf-8')
            rc_c, payload_c, err_c = self._run_pick_cli(
                tmp_path,
                {'pool1-a': 0.2, 'pool1-b': 0.4, 'pool2-a': 2.5},
                'claude',
                state,
                pools_path,
            )
            # Antigravity is unaffected by pool #1 Claude cooldown and still picks lowest-load pool #1 host.
            rc_a, payload_a, _err_a = self._run_pick_cli(
                tmp_path,
                {'pool1-a': 0.2, 'pool1-b': 0.4, 'pool2-a': 2.5},
                'antigravity',
                state,
                pools_path,
            )
        self.assertEqual(rc_c, 0, payload_c)
        self.assertEqual(payload_c.get('host'), 'pool2-a')
        self.assertEqual(payload_c.get('org_uuid'), self.POOL_2)
        self.assertIn('skip pool1-a (claude usage gate: blocked)', err_c)
        self.assertIn('skip pool1-b (claude usage gate: blocked)', err_c)
        self.assertEqual(rc_a, 0, payload_a)
        self.assertEqual(payload_a.get('host'), 'pool1-a')

    def test_both_pools_cooled_down_or_corrupt_state_fails_closed_for_claude(self):
        import json
        import time

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            state = tmp_path / 'ug-state'
            pools_path = tmp_path / 'claude-pool-cooldowns.json'
            self._write_host_cache(state, 'pool1-a', 20.0, self.POOL_1)
            self._write_host_cache(state, 'pool2-a', 20.0, self.POOL_2)

            # Case 1: Both pools cooled down -> Claude fails closed, Antigravity still allowed.
            pools_path.write_text(json.dumps({
                'schema': 1,
                'pools': {
                    self.POOL_1: {'until': time.time() + 3600, 'reason': 'monthly spend limit'},
                    self.POOL_2: {'until': time.time() + 3600, 'reason': 'usageLimitReached'},
                },
            }), encoding='utf-8')
            rc_c, payload_c, _ = self._run_pick_cli(
                tmp_path, {'pool1-a': 0.2, 'pool2-a': 0.5}, 'claude', state, pools_path,
            )
            rc_a, payload_a, _ = self._run_pick_cli(
                tmp_path, {'pool1-a': 0.2, 'pool2-a': 0.5}, 'antigravity', state, pools_path,
            )
            self.assertEqual(rc_c, 1)
            self.assertFalse(payload_c.get('ok'))
            self.assertTrue(payload_c.get('claude_blocked'))
            self.assertIn(self.POOL_1, payload_c.get('reason', ''))
            self.assertIn(self.POOL_2, payload_c.get('reason', ''))
            self.assertEqual(rc_a, 0)
            self.assertEqual(payload_a.get('host'), 'pool1-a')

            # Case 2: Malformed pool cooldown JSON -> Claude fails closed.
            pools_path.write_text('{broken json', encoding='utf-8')
            rc_bad, payload_bad, _ = self._run_pick_cli(
                tmp_path, {'pool1-a': 0.2, 'pool2-a': 0.5}, 'claude', state, pools_path,
            )
            self.assertEqual(rc_bad, 1)
            self.assertFalse(payload_bad.get('ok'))
            self.assertTrue(payload_bad.get('claude_blocked'))

            # Case 3: Malformed claude-rate-limits.json on all hosts -> Claude fails closed.
            pools_path.unlink()
            for host in ('pool1-a', 'pool2-a'):
                p = state / 'hosts' / host.lower() / 'claude-rate-limits.json'
                p.write_text('{corrupt', encoding='utf-8')
            rc_rl, payload_rl, _ = self._run_pick_cli(
                tmp_path, {'pool1-a': 0.2, 'pool2-a': 0.5}, 'claude', state, pools_path,
            )
            self.assertEqual(rc_rl, 1)
            self.assertFalse(payload_rl.get('ok'))
            self.assertTrue(payload_rl.get('claude_blocked'))


if __name__ == '__main__':
    unittest.main()
