#!/usr/bin/env python3
"""Select changed, adjacent, importer and configured directory guard suites.

In a project's .agents/head-checks.conf command, before {files}, add repeatable
--directory-guard DIRECTORY GUARD pairs, both literal paths relative to --root:
--root web --runner 'bun test --isolate' --directory-guard src/admin guards/copy.test.ts
Quote paths containing spaces. DIRECTORY matches descendants by path segment,
including deleted paths (pass both old and new paths for renames). Duplicate
guards run once. No mappings preserves the existing selection. Empty, absolute,
parent-traversing or escaping paths, missing/non-unit guards and existing files
used as directories fail with exit 2, even without changes. Deleted directories
are allowed; '.' maps the whole root. Existing browser availability rules apply.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

SOURCE_SUFFIXES = ('.ts', '.tsx', '.js', '.jsx', '.mts', '.mjs')
PLACEHOLDER_DATABASE = 'postgresql://test:test@localhost:5432/test'


def is_test(path):
    # Playwright specs (*.spec.*) under an e2e directory are not bun tests.
    # *.test.* files there stay bun tests (for example app/api/e2e route tests).
    if 'e2e' in path.parts and '.spec.' in path.name:
        return False
    # *.db.spec.* files are integration specs that need a test database.
    if '.db.spec.' in path.name:
        return False
    return any(marker in path.name for marker in ('.test.', '.spec.')) and path.suffix in SOURCE_SUFFIXES


def source_key(path):
    # TS imports may use JS extensions, or no extension at all.
    return path.with_suffix('') if path.suffix in SOURCE_SUFFIXES else path


def read_aliases(root):
    config = root / 'tsconfig.json'
    if not config.exists():
        return root, {}
    # tsconfig permits comments and trailing commas. Preserve strings such as @/*.
    text = re.sub(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/',
                  lambda match: match[0] if match[0].startswith('"') else '', config.read_text())
    options = json.loads(re.sub(r',\s*([}\]])', r'\1', text)).get('compilerOptions', {})
    return root / options.get('baseUrl', '.'), options.get('paths', {})


def import_targets(specifier, test, root, base, aliases):
    if specifier.startswith('.'):
        return [test.parent / specifier]
    # Source-contract suites also name root-relative files as path#symbol keys.
    source_path = Path(specifier.partition('#')[0])
    targets = [root / source_path] if source_path.suffix in SOURCE_SUFFIXES else []
    for alias, replacements in aliases.items():
        prefix, star, suffix = alias.partition('*')
        if (star and specifier.startswith(prefix) and specifier.endswith(suffix)) or specifier == alias:
            middle = specifier[len(prefix):len(specifier) - len(suffix) if suffix else None] if star else ''
            targets.extend(base / value.replace('*', middle) for value in replacements)
    return targets


class DirectoryGuardError(ValueError):
    pass


def directory_guard_paths(root, mappings):
    pairs = []
    for directory, guard in mappings:
        paths = []
        for name in (directory, guard):
            relative = Path(name)
            if not name or relative.is_absolute() or '..' in relative.parts:
                raise DirectoryGuardError(f'directory guard: expected a root-relative path: {name!r}')
            target = (root / relative).resolve()
            if not target.is_relative_to(root):
                raise DirectoryGuardError(f'directory guard: path escapes --root: {name!r}')
            paths.append(target)
        directory_path, guard_path = paths
        if directory_path.exists() and not directory_path.is_dir():
            raise DirectoryGuardError(f'directory guard: not a directory: {directory!r}')
        if not guard_path.is_file() or not is_test(guard_path):
            raise DirectoryGuardError(f'directory guard: missing or excluded unit test: {guard!r}')
        pairs.append((directory_path, guard_path))
    return pairs


def select_changed_tests(root, files, on_test_change=(), directory_guards=()):
    root = root.resolve()
    mappings = directory_guard_paths(root, directory_guards)
    changed = [Path(name).resolve() for name in files if Path(name).resolve().is_relative_to(root)]
    tests = {guard for directory, guard in mappings
             if any(path != directory and path.is_relative_to(directory) for path in changed)}
    # Repo-wide contract suites scan every test file, so any added, renamed or deleted test triggers them.
    if any(is_test(path) for path in changed):
        for pattern in on_test_change:
            tests.update(item for item in root.glob(pattern) if item.is_file() and is_test(item))
    modules = {source_key(path) for path in changed if path.suffix in SOURCE_SUFFIXES}
    for path in changed:
        if path.is_file() and is_test(path):
            tests.add(path)
        if path.suffix in SOURCE_SUFFIXES:
            for pattern in (path.stem + '.test.*', path.stem + '.spec.*', '__tests__/*.test.*', '__tests__/*.spec.*'):
                tests.update(item for item in path.parent.glob(pattern) if item.is_file() and is_test(item))
    if modules:
        base, aliases = read_aliases(root)
        for directory, dirs, names in os.walk(root):
            dirs[:] = [name for name in dirs if name not in ('node_modules', '.git', '.next', 'generated', 'dist')]
            for name in names:
                test = Path(directory) / name
                if not is_test(test):
                    continue
                # Includes import/export-from, require, import(), mock.module and vi.mock.
                specifiers = re.findall(r'''["']([^"'\n]+)["']''', test.read_text(errors='replace'))
                for specifier in specifiers:
                    candidates = import_targets(specifier, test, root, base, aliases)
                    if any(source_key(candidate.resolve()) in modules or source_key((candidate / 'index').resolve()) in modules for candidate in candidates):
                        tests.add(test)
                        break
    return sorted(tests)


def ensure_dependencies(root):
    """Install packages and generate the Prisma client in a fresh checkout. 0 means ready."""
    root = Path(root)
    if not (root / 'package.json').is_file() or (root / 'node_modules').exists():
        return 0
    env = dict(os.environ, DATABASE_URL=PLACEHOLDER_DATABASE)
    commands = [['bun', 'install', '--frozen-lockfile', '--ignore-scripts']]
    if (root / 'prisma' / 'schema.prisma').is_file() or (root / 'prisma.config.ts').is_file():
        commands.append(['bunx', '--no-install', 'prisma', 'generate'])
    for command in commands:
        print('Component check:', shlex.join(command), 'cwd=' + str(root), flush=True)
        result = subprocess.run(command, cwd=root, env=env)
        if result.returncode and command[:2] == ['bunx', '--no-install']:
            fallback = ['bunx', 'prisma', 'generate']
            print('Component check:', shlex.join(fallback), 'cwd=' + str(root), flush=True)
            result = subprocess.run(fallback, cwd=root, env=env)
        if result.returncode:
            return result.returncode
    return 0


PLAYWRIGHT_IMPORT = re.compile(
    r"(?:from\s*|require\s*\()?[\"'](?:@playwright/test|playwright(?:-core)?)[\"']|chromium\.launch"
)
_LOCAL_SPECIFIER = r"""(?:\.\.?(?:/[^"'\n]*)?|@/[^"'\n]*)"""
LOCAL_IMPORT = re.compile(
    r"""(?:^|[;\n])[ \t]*(?:import|export)\s+(?!type(?:\s*\{|\s*\*|\s+(?!from\b)\w))[^;'"]*?\bfrom\s*["'](""" + _LOCAL_SPECIFIER + r""")["']"""
    r"""|\bimport\s*(?:\(\s*)?["'](""" + _LOCAL_SPECIFIER + r""")["']"""
    r"""|\brequire\s*\(\s*["'](""" + _LOCAL_SPECIFIER + r""")["']"""
)


def _resolve_candidate(candidate, directory_only=False):
    if not directory_only:
        if candidate.is_file():
            return candidate.resolve() if candidate.suffix in SOURCE_SUFFIXES else None
        stem = source_key(candidate)
        if stem.name not in ('', '.', '..'):
            for suffix in SOURCE_SUFFIXES:
                target = stem.with_name(stem.name + suffix)
                if target.is_file():
                    return target.resolve()
    if candidate.is_dir():
        for suffix in SOURCE_SUFFIXES:
            target = candidate / ('index' + suffix)
            if target.is_file():
                return target.resolve()
    return None


def _alias_root(start, root):
    if root is not None:
        return Path(root).resolve()
    for parent in start.parents:
        if (parent / 'tsconfig.json').is_file() or (parent / 'package.json').is_file():
            return parent
    return None


def _load_aliases(root):
    if root is None:
        return None, {}
    try:
        base, aliases = read_aliases(root)
    except (OSError, ValueError, TypeError, AttributeError):
        return root, {}
    return base, aliases if isinstance(aliases, dict) else {}


def _resolve_local_import(importer, specifier, root, base, aliases):
    directory_only = specifier in ('.', '..') or specifier.endswith(('/', '/.', '/..'))
    if specifier.startswith('.'):
        return _resolve_candidate(importer.parent / specifier, directory_only)
    if not specifier.startswith('@/') or root is None:
        return None
    candidates = []
    for alias, replacements in aliases.items():
        if not isinstance(replacements, list):
            continue
        prefix, star, suffix = alias.partition('*')
        if (star and specifier.startswith(prefix) and specifier.endswith(suffix)) or specifier == alias:
            middle = specifier[len(prefix):len(specifier) - len(suffix) if suffix else None] if star else ''
            for value in replacements:
                if isinstance(value, str):
                    candidates.append(base / value.replace('*', middle))
    candidates.append(root / 'src' / specifier[2:])
    for candidate in candidates:
        target = _resolve_candidate(candidate, directory_only)
        if target is not None:
            return target
    return None


def _local_import_targets(path, text, root, base, aliases):
    targets = []
    for match in LOCAL_IMPORT.finditer(text):
        specifier = match.group(1) or match.group(2) or match.group(3)
        target = _resolve_local_import(path, specifier, root, base, aliases)
        if target is not None:
            targets.append(target)
    return targets


def browser_test(path, max_depth=2, root=None):
    start = Path(path).resolve()
    resolved_root = _alias_root(start, root)
    base, aliases = _load_aliases(resolved_root)
    queue = [(start, 0)]
    visited = {start}
    while queue:
        current, depth = queue.pop(0)
        try:
            text = current.read_text(errors='replace')
        except OSError:
            continue
        if PLAYWRIGHT_IMPORT.search(text):
            return True
        if depth >= max_depth:
            continue
        for target in _local_import_targets(current, text, resolved_root, base, aliases):
            if target not in visited:
                visited.add(target)
                queue.append((target, depth + 1))
    return False


def browser_available(root):
    # Probe the installed browser path without launching a browser.
    try:
        probe = subprocess.run(['bun', '-e', 'const {chromium}=await import("playwright"); process.exit(require("fs").existsSync(chromium.executablePath())?0:1)'], cwd=root, capture_output=True, timeout=10)
        return probe.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def run_scoped_tests(root, runner, files, on_test_change=(), directory_guards=()):
    tests = select_changed_tests(root, files, on_test_change, directory_guards)
    browser = [path for path in tests if browser_test(path, root=root)]
    if browser and not browser_available(root):
        for path in browser:
            print('UNCHECKED: ' + str(path.relative_to(root.resolve())) + ' (Playwright browser unavailable; rerun on browser host)', flush=True)
        tests = [path for path in tests if path not in browser]
    paths = ['./' + str(path.relative_to(root.resolve())) for path in tests]
    print('Scoped tests:', len(paths), flush=True)
    for path in paths:
        print('Selected:', path, flush=True)
    if not paths:
        return 0
    result = ensure_dependencies(root)
    if result:
        return result
    env = dict(os.environ, DATABASE_URL=PLACEHOLDER_DATABASE)
    return subprocess.run(shlex.split(runner) + paths, cwd=root, env=env).returncode


def run_command(command, cwd=Path('.')):
    print('Component check:', shlex.join(command), 'cwd=' + str(cwd), flush=True)
    subprocess.run(command, cwd=cwd, check=True)


def has_python_tests(directory):
    return any(directory.glob('test_*.py')) or any(directory.glob('*_test.py'))


def find_bash5():
    # SCOPED_TESTS_BASH_CANDIDATES replaces the Homebrew defaults, for tests.
    override = os.environ.get('SCOPED_TESTS_BASH_CANDIDATES')
    fallbacks = [item for item in override.split(os.pathsep) if item] if override is not None else ['/opt/homebrew/bin/bash', '/usr/local/bin/bash']
    for candidate in [shutil.which('bash'), *fallbacks]:
        if candidate and os.path.exists(candidate) and subprocess.run([candidate, '-c', '((BASH_VERSINFO[0] >= 5))']).returncode == 0:
            return candidate
    return None


def missing_tool(script, bash5):
    text = script.read_text(errors='replace')
    if re.search(r'\bflock\b', text) and not shutil.which('flock'):
        return 'flock'
    if not bash5 and re.search(r'BASH_VERSINFO|bash (?:>= ?)?5', text):
        return 'bash 5'
    return None


def run_shell_tests(directory):
    bash5 = find_bash5()
    for script in sorted(directory.glob('*.test.sh')):
        missing = missing_tool(script, bash5)
        if missing:
            print('SKIPPED:', script, f'(needs {missing}, not on this host; rerun on a host that has it)', flush=True)
            continue
        command = [bash5 or 'bash', str(script)]
        print('Component check:', shlex.join(command), flush=True)
        # Child scripts that run `bash` must also get bash 5.
        env = dict(os.environ, PATH=os.path.dirname(bash5) + os.pathsep + os.environ['PATH']) if bash5 else None
        result = subprocess.run(command, env=env)
        if result.returncode:
            return result.returncode
    return 0


def component_checks(root, phase, files):
    paths = [Path(name) for name in files]
    existing = [path for path in paths if path.is_file()]
    marketing = root == Path('web') and any(path.parts[0] == 'marketing' for path in paths)
    if phase == 'lint':
        for path in paths:
            supported = (path.is_relative_to(root) or path.suffix in ('.md', '.sh', '.py')
                         or str(path).startswith(('docs/', 'changelog.d/'))
                         or str(path) == '.agents/head-checks.conf'
                         or (root == Path('web') and (str(path).startswith('marketing/') or (path.parent == Path('bin') and path.suffix == '.ts')))
                         or (path.parent == Path('.github/workflows') and path.suffix in ('.yml', '.yaml')))
            if not supported:
                print('UNCHECKED:', path, flush=True)
        python_files = [str(path) for path in existing if path.suffix == '.py']
        if python_files:
            run_command(['python3', '-m', 'py_compile', *python_files])
        workflows = [str(path) for path in existing if path.parent == Path('.github/workflows') and path.suffix in ('.yml', '.yaml')]
        if workflows:
            run_command(['bun', '-e', 'for (const f of process.argv.slice(1)) { Bun.YAML.parse(await Bun.file(f).text()); console.log("YAML parsed:", f); }', *workflows])
        if marketing:
            run_command(['bun', 'install', '--frozen-lockfile', '--ignore-scripts'], Path('marketing'))
            targets = [str(path.relative_to('marketing')) for path in existing if path.is_relative_to('marketing') and path.suffix in ('.ts', '.tsx', '.js', '.jsx', '.json', '.jsonc', '.css')]
            if targets:
                # Marketing has its own tsconfig and no lint config; use Biome's defaults there.
                run_command(['bunx', '--package', '@biomejs/biome', 'biome', 'check', '--no-errors-on-unmatched', '--', *targets], Path('marketing'))
    elif phase == 'typecheck':
        if marketing:
            run_command(['bunx', '--no-install', 'next', 'typegen'], Path('marketing'))
            run_command(['bunx', '--no-install', 'tsc', '--noEmit'], Path('marketing'))
    elif phase == 'tests':
        directories = set()
        for path in existing:
            if path.suffix == '.py':
                directories.update(directory for directory in (path.parent / 'tests', path.parent.parent / 'tests') if directory.is_dir())
        for directory in sorted(directories):
            if has_python_tests(directory):
                # Exit 5 means pytest collected nothing, which is not a failure.
                print('Component check: python3 -m pytest', directory, flush=True)
                if subprocess.run(['python3', '-m', 'pytest', str(directory)]).returncode not in (0, 5):
                    return 1
            result = run_shell_tests(directory)
            if result:
                return result
        if root == Path('web'):
            bin_files = [str(path) for path in paths if path.parent == Path('bin') and path.suffix == '.ts']
            if bin_files:
                result = run_scoped_tests(Path('bin'), 'bun test --isolate', bin_files)
                if result:
                    return result
            if marketing:
                result = run_scoped_tests(Path('marketing'), 'bun test --isolate', files)
                if result:
                    return result
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--runner', required=True)
    parser.add_argument('--components', choices=('lint', 'typecheck', 'tests'))
    parser.add_argument('--on-test-change', action='append', default=[], metavar='GLOB',
                        help='tests under --root to add whenever any changed file is a test')
    parser.add_argument('--directory-guard', action='append', nargs=2, default=[],
                        metavar=('DIRECTORY', 'GUARD'),
                        help='repeatable root-relative directory and unit-test path pair; '
                             'select GUARD for changed descendants, including deleted paths; '
                             'invalid mappings fail with exit 2')
    parser.add_argument('files', nargs='*')
    args = parser.parse_args()
    if args.components and args.directory_guard:
        parser.error('--directory-guard applies to scoped tests, not --components')
    try:
        if args.components:
            return component_checks(args.root, args.components, args.files)
        return run_scoped_tests(args.root, args.runner, args.files, args.on_test_change, args.directory_guard)
    except DirectoryGuardError as error:
        parser.error(str(error))
    except subprocess.CalledProcessError as error:
        return error.returncode


def gate_main():
    """main(), but a usage error or an internal crash says `infra:` so head-checks files `red gate: run-scoped-tests`.

    A test failure is the runner's own exit status and never says it (#1746)."""
    try:
        return main()
    except SystemExit as error:
        if error.code == 2:
            print('infra: run-scoped-tests: usage error (exit 2), the gate did not run the tests', file=sys.stderr)
        raise
    except Exception:
        import traceback
        traceback.print_exc()
        print('infra: run-scoped-tests: internal error, the gate did not run the tests', file=sys.stderr)
        return 70


if __name__ == '__main__':
    raise SystemExit(gate_main())
