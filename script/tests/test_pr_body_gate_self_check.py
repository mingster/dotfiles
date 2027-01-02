"""#1237: Self-check accepts bunx, npx, uv, node and a 'Command (from dir):' heading, and still refuses prose."""
import importlib.util
import unittest
from pathlib import Path

base = Path(__file__).parent.parent
spec = importlib.util.spec_from_file_location('pr_body_gate', base / 'pr-body-gate.py')
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


def check(section):
    return gate.self_check_has_command_and_output('## Acceptance\n- [x] Done.\n\n## Self-check\n' + section)


class SelfCheckCommandTests(unittest.TestCase):
    def test_runner_commands_pass(self):
        for cmd in ('bunx playwright test e2e/a.spec.ts', 'npx vitest run', 'uv run pytest', 'node build.js'):
            self.assertTrue(check('```\n%s\n```\n3 passed\n' % cmd), cmd)

    def test_mobile_and_native_commands_pass(self):
        for cmd in (
            './gradlew testDebugUnitTest',
            'gradlew test',
            'xcodebuild test -scheme App',
            'swift test',
            'cargo test --workspace',
            'go test ./...',
        ):
            self.assertTrue(check('```\n%s\n```\n3 passed\n' % cmd), cmd)

    def test_command_tokens_inside_paths_do_not_match(self):
        for text in ('ok script/app.go', 'ok Sources/Model.swift', 'ok android/gradlew', 'ok foo-cargo', 'ok bar./gradlew'):
            self.assertFalse(check('%s\nAll good.\n' % text), text)

    def test_command_heading_with_parens_passes(self):
        self.assertTrue(check('Command (from web/, with the dev server up):\n```\nmake it\n```\n3 passed\n'))

    def test_plain_command_heading_still_passes(self):
        self.assertTrue(check('Command: make it\n3 passed\n'))

    def test_output_line_naming_a_sh_file_is_not_a_command(self):
        # #1480: \bsh\b matched inside 'test.sh', so this output line counted as a command.
        self.assertTrue(check('$ bash script/a.test.sh\nok script/b.test.sh\n'))

    def test_prose_only_fails(self):
        self.assertFalse(check('I looked at the page and it works.\nEverything is fine.\n'))

    def test_command_word_in_prose_without_colon_fails(self):
        self.assertFalse(check('Commands were fine.\nAll good.\n'))


def _diff_for(path):
    return 'diff --git a/{0} b/{0}\n--- a/{0}\n+++ b/{0}\n@@ -1 +1 @@\n-let x = 1\n+let x = 2\n'.format(path)


class UiSwiftKtFolderTests(unittest.TestCase):
    def test_uppercase_and_lowercase_ui_folders_count_as_ui(self):
        for path in (
            'ios/App/UI/Row.swift',
            'UI/Row.swift',
            'android/app/UI/Row.kt',
            'ios/App/ui/Row.swift',
            'ios/App/RowView.swift',
        ):
            self.assertEqual(gate.ui_diff_paths(_diff_for(path)), [path], path)

    def test_uppercase_ui_folder_requires_real_ui_check(self):
        body = (
            'Closes #51\n'
            'Mobile parity: ios-only (iOS row tweak)\n'
            'Builder: agent=claude model=claude-sonnet-5-5\n\n'
            '## Verification\n'
            '$ swift test\n'
            '3 passed\n'
        )
        for path in ('ios/App/UI/Row.swift', 'android/app/UI/Row.kt'):
            reason = gate.finish_block_reason(body, diff=_diff_for(path))
            self.assertIsNotNone(reason, path)
            self.assertIn('helper unit tests alone', reason, path)

    def test_names_only_containing_ui_letters_do_not_count(self):
        body = (
            'Closes #51\n'
            'Builder: agent=claude model=claude-sonnet-5-5\n\n'
            '## Verification\n'
            '$ swift test\n'
            '3 passed\n'
        )
        for path in (
            'ios/App/Build/Guide.swift',
            'ios/App/UIDGenerator.swift',
            'android/app/UIDGenerator.kt',
            'ios/App/UID/Row.swift',
            'ios/App/UUID.swift',
        ):
            self.assertEqual(gate.ui_diff_paths(_diff_for(path)), [], path)
            self.assertIsNone(gate.finish_block_reason(body, diff=_diff_for(path)), path)


if __name__ == '__main__':
    unittest.main()
