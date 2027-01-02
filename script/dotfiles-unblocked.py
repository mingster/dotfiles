#!/usr/bin/env python3
"""Drop issues whose body names an open or unreadable `Blocked by #N` (same check fleet-watch uses, #1823).

Usage: dotfiles-unblocked.py <fleet-watch.py> <repo> [<issues-json>|-]
Reads issues JSON from standard input when <issues-json> is omitted or `-`.
Prints the issues that are not blocked as JSON.
"""
import importlib.util
import json
import sys


def main(argv):
    if len(argv) < 3 or len(argv) > 4:
        raise SystemExit('usage: dotfiles-unblocked.py <fleet-watch.py> <repo> [<issues-json>|-]')
    path, repo = argv[1:3]
    if len(argv) == 3 or argv[3] == '-':
        if sys.stdin.isatty():
            raise SystemExit('dotfiles-unblocked: expected issues JSON on stdin or as arg 3')
        raw = sys.stdin.read()
    else:
        raw = argv[3]
    issues = json.loads(raw)
    if not isinstance(issues, list):
        raise SystemExit('dotfiles-unblocked: expected JSON list')
    spec = importlib.util.spec_from_file_location('fleet_watch_blockers', path)
    fw = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = fw
    spec.loader.exec_module(fw)
    cache = {}
    keep = []
    for issue in issues:
        open_refs, unknown = fw.issue_open_blockers(issue, repo, fw.fetch_ref_state, cache)
        if not open_refs and not unknown:
            keep.append(issue)
    print(json.dumps(keep))


if __name__ == '__main__':
    main(sys.argv)
