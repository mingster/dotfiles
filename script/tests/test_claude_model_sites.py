"""#2499 Fix round 1, tests 14 and 15: one Claude model matcher, and no place hands a builder its own Claude model.

A new place under script/ that names fable, opus or sonnet is caught by the tripwire in script-docs-coverage.test.sh,
whose failure text sends you here.
"""
import contextlib
import importlib.util
import io
import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402  keeps log lines off ~/.orca/logs

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import asdf_pin  # noqa: E402

asdf_pin.pin()

ROOT = Path(__file__).resolve().parent.parent
PRESETS = str(ROOT.parent / ".orca" / "presets.json")


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ug = _load("ug_sites", ROOT / "usage-gate.py")
fw = _load("fw_sites", ROOT / "fleet-watch.py")
ug.antigravity_models = lambda: None  # never run the Antigravity CLI

BUILDER_IDS = {
    "fable": ("fable", "claude-fable-5-2", "claude-fable-5-2-high"),
    "opus": ("opus", "claude-opus-5-5", "claude-opus-5-5-high"),
    "sonnet": ("sonnet", "claude-sonnet-5-5", "claude-sonnet-5-5-medium"),
}


def gate_pick(*args, others_blocked):
    def fake_run(provider, *_args, **_kwargs):
        blocked = others_blocked and provider != "claude"
        return {"provider": provider, "verdict": "blocked" if blocked else "allowed", "ceiling": 95,
                "weekly_used": 96 if blocked else 10, "reserve": 0}

    env = {"USAGE_GATE_PRESETS": PRESETS, "FLEET_PULL_CONFIG": "/nonexistent"}
    with mock.patch.dict(os.environ, env), mock.patch.object(ug, "run", side_effect=fake_run), \
            contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
        ug.main(["pick", "--json", *args])
    return json.loads(out.getvalue()).get("selected") or {}


class ClaudeModel(unittest.TestCase):
    def test_14_claude_model_table(self):
        table = {
            "fable": "fable", "Fable": "fable", "claude-fable-5-2": "fable", "claude-fable-5-2-high": "fable",
            "opus": "opus", "claude-opus-5-5": "opus",
            "sonnet": "sonnet", "claude-sonnet-5-5-medium": "sonnet",
            "haiku": "haiku",
            "gemini-4-neon-high": None, "grok-4.7": None, "": None,
        }
        for name, expected in table.items():
            with self.subTest(name=name):
                self.assertEqual(ug.claude_model(name), expected)


class NoPlaceReturnsTheBuilderModel(unittest.TestCase):
    """Test 15: every Python place that picks a Claude model, for every id form of the builder's model."""

    def check(self, place, builder, picked):
        self.assertIsNotNone(picked, (place, builder))
        self.assertNotEqual(ug.claude_model(picked), ug.claude_model(builder), (place, builder, picked))

    def test_15_walk(self):
        for word, ids in BUILDER_IDS.items():
            other = next(w for w in BUILDER_IDS if w != word)
            for builder in ids:
                with self.subTest(builder=builder):
                    for role in ("qa-sdet", "reviewer"):
                        picked = gate_pick("--role", role, "--avoid-family", "claude", "--avoid-model", builder,
                                           others_blocked=True)
                        self.check("gate fallback, avoid, " + role, builder, picked.get("model"))
                        picked = gate_pick("--role", role, "--avoid-family", "claude", "--avoid-model", other,
                                           "--skip-model", builder, others_blocked=True)
                        self.check("gate fallback, skip, " + role, builder, picked.get("model"))
                    for extra in (("--role", "architect-pm"), ("--role", "fullstack-dev"),
                                  ("--role", "fullstack-dev", "--tier", "strong"),
                                  ("--role", "fullstack-dev", "--tier", "medium"),
                                  ("--role", "fullstack-dev", "--sensitive")):
                        picked = gate_pick(*extra, "--skip-model", builder, others_blocked=False)
                        self.check("gate chain, skip, " + " ".join(extra), builder, picked.get("model"))
                    candidates = [{"provider": "claude", "model": model, "verdict": "allowed", "eligible": False,
                                   "same_family_fallback": True} for model in ("fable", "opus", "sonnet")]
                    picked = fw.choose_pick({"candidates": candidates}, avoid=("claude", builder))
                    self.check("choose_pick candidate path", builder, picked and picked[1])
                    refused = {"candidates": [{"provider": "claude", "model": "sonnet", "verdict": "allowed",
                                               "eligible": False}]}
                    picked = fw.choose_pick(refused, avoid=("claude", builder), avoid_providers=("cursor",))
                    self.check("choose_pick last loop", builder, picked and picked[1])


if __name__ == "__main__":
    unittest.main()
