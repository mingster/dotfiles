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


if __name__ == '__main__':
    unittest.main()
