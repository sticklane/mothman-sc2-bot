import hashlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import drill_worker
from replay_fronts import runner_unit_kinds


class InstalledQualification(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.installed = self.root / "eval-loop"
        self.installed.mkdir()
        self.runner = self.installed / "live-arena.py"
        self.runner.write_text('UNIT_IDS: dict[str, int] = {"marine": 48}\n')
        package = patch.object(drill_worker, "HERE", self.installed)
        package.start()
        self.addCleanup(package.stop)

    def test_installed_sibling_and_frozen_lookup_keep_distinct_packages(self):
        sibling = self.installed / "drill_decision_audit.py"
        sibling.touch()
        frozen = self.root / "snapshot/tools/sc2-tactics-arena.py"
        frozen.parent.mkdir(parents=True)
        frozen.touch()
        self.assertEqual(drill_worker.qualification_helper(self.runner), sibling)
        expected = frozen.parent / "eval-loop/drill_decision_audit.py"
        self.assertEqual(drill_worker.qualification_helper(frozen), expected)
        self.assertFalse(expected.exists())

    def test_redirected_auditor_is_rejected(self):
        alternate = self.root / "alternate.py"
        alternate.touch()
        (self.installed / "drill_decision_audit.py").symlink_to(alternate)
        with self.assertRaisesRegex(ValueError, "Redirected decision auditor"):
            drill_worker.qualification_helper(self.runner)

    def test_runner_unit_ids_use_verified_bytes_without_executing_source(self):
        self.runner.write_text('raise RuntimeError("must not execute")\nUNIT_IDS = {"siege-tank": 33}\n')
        actual = hashlib.sha256(self.runner.read_bytes()).hexdigest()
        self.assertEqual(runner_unit_kinds(self.runner, actual), {33: "siegetank"})
        with self.assertRaisesRegex(ValueError, "digest disagrees"):
            runner_unit_kinds(self.runner, "0" * 64)

    def test_missing_frozen_helper_never_uses_installed_sibling(self):
        (self.installed / "drill_decision_audit.py").touch()
        frozen = self.root / "snapshot/tools/sc2-tactics-arena.py"
        frozen.parent.mkdir(parents=True)
        frozen.touch()
        row = {"id": "fronts", "rival_sha256": "proof", "scoring_mode": "combat"}
        manifest = {}
        with patch.object(drill_worker.subprocess, "run") as run:
            drill_worker.qualify_combat_fronts(
                {"scenarios": [row]}, {"fronts": {"fights": [{}]}}, frozen,
                self.root / "arena.json", self.root / "case.json", manifest,
            )
        self.assertFalse(row["decision_training"]["eligible"])
        self.assertIn(str(frozen.parent / "eval-loop/drill_decision_audit.py"), manifest["decision_training_error"])
        run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
