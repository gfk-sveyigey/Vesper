"""Exercise the production resolved-pin verifier against exact and mismatched lock data."""
import copy
import importlib.util
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("verify_playback_dependencies", ROOT / "BuildSupport/verify_playback_dependencies.py")
VERIFIER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VERIFIER)


class PlaybackDependencyVerificationTests(unittest.TestCase):
    def setUp(self):
        self.declared = json.loads((ROOT / "Playback/Dependencies.json").read_text())
        self.resolved = {"pins": [{"identity": identity, "location": self.declared[name]["repository"],
                                  "state": {field: self.declared[name][field] for field in ("version", "revision")}}
                                 for name, identity in [("AetherEngine", "aetherengine"), ("FFmpegBuild", "ffmpegbuild-spm"), ("LibDovi", "libdovi")]]}

    def test_official_exact_resolved_summary(self):
        result = VERIFIER.verify(self.resolved, self.declared)
        self.assertEqual(result["pins"], self.resolved["pins"])
        self.assertEqual(result["aetherConfiguredOptionalTraits"], [])

    def test_mismatched_and_obsolete_resolutions_are_rejected(self):
        for field, value in [("revision", "0" * 40), ("version", "7.87.0")]:
            damaged = copy.deepcopy(self.resolved)
            damaged["pins"][0]["state"][field] = value
            with self.assertRaises(ValueError):
                VERIFIER.verify(damaged, self.declared)
        for mutation in ["obsolete", "vendor"]:
            damaged = copy.deepcopy(self.resolved)
            if mutation == "obsolete":
                damaged["pins"].append(dict(damaged["pins"][1], identity="ffmpegbuild"))
            else:
                damaged["pins"][1]["location"] = "https://example.invalid/FFmpegBuild-SPM.git"
            with self.assertRaises(ValueError):
                VERIFIER.verify(damaged, self.declared)
