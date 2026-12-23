"""Keep manual comparison releases separate from automatic promotion."""

import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.aiarena_push import comparison_targets
from tools.native_deploy import ROSTER


class ComparisonTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.folder = self.root / "comparison/ladder"
        self.folder.mkdir(parents=True)
        self.specs = []
        for race in "PTXZ":
            base = "Mothman-" + race
            self.package(base)
            for suffix, group in [("", "v1"), ("2", "v2"), ("C", "vc")]:
                name = base + suffix
                self.specs.append((ROSTER[name], name, group, "unused", base))

    def package(self, base, version="abc123abc123", native=False):
        path = "bots/" + ("Mothman-R" if base == "Mothman-X" else base) + ".rkt"
        cfg = {"BuildVersion": version, "BotName": base, "BotPath": path}
        with zipfile.ZipFile(self.folder / (base + ".zip"), "w") as z:
            z.writestr("config.json", json.dumps(cfg))
            z.writestr(path, "")
            if native:
                z.writestr("native_manifest.json", "{}")

    def targets(self, selector="comparison-abc123abc123", ref="refs/heads/main"):
        return comparison_targets(self.specs, selector, ref, self.root)

    def test_only_eight_correct_slots_and_staged_packages(self):
        selected = self.targets()
        self.assertEqual(len(selected), 8)
        self.assertEqual({row[2] for row in selected}, {"v2", "vc"})
        for bot, name, _, archive, base in selected:
            self.assertEqual(bot, ROSTER[name])
            self.assertEqual(Path(archive), self.folder / (base + ".zip"))

    def test_reject_wrong_release_or_roster(self):
        with self.assertRaises(ValueError):
            self.targets("comparison-123abc123abc")
        with self.assertRaises(ValueError):
            self.targets(ref="refs/heads/other")
        self.specs.append(self.specs[-1])
        with self.assertRaises(ValueError):
            self.targets()
        self.specs = self.specs[:-2]
        with self.assertRaises(ValueError):
            self.targets()

    def test_reject_mixed_versions_or_engine(self):
        self.package("Mothman-T", version="123abc123abc")
        with self.assertRaises(ValueError):
            self.targets()
        self.package("Mothman-T", native=True)
        with self.assertRaises(ValueError):
            self.targets()


if __name__ == "__main__":
    unittest.main()
