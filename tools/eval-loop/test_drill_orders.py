import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from drill_orders import compare, plan, stage


class DrillOrders(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.replay = root / "game.SC2Replay"
        self.replay.write_bytes(b"fixture")
        self.folder = root / "capture"
        stage(self.folder, self.replay, "Terran", 2, 8, 4, 16)
        self.inputs = plan(self.folder, None, "Terran", 4, 12)

    def test_staging(self):
        (game,) = self.inputs["games"]
        self.assertEqual(game["ticks"], [4, 8, 12])
        self.assertEqual(game["side"], 2)
        name = hashlib.sha256(b"fixture").hexdigest() + "-2"
        self.assertEqual(Path(game["data"]), self.folder / name / "data.pb")
        self.assertEqual((self.folder / (name + ".SC2Replay")).read_bytes(), b"fixture")
        self.assertTrue((self.folder / "observe_workers.py").is_file())
        with self.assertRaises(FileExistsError):
            stage(self.folder, self.replay, "Terran", 2, 8, 4, 16)

    def test_reject_missing_history_and_incorrect_race(self):
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Zerg", 4, 12)
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Terran", 4, 4)
        path = self.folder / "contacts.json"
        data = json.loads(path.read_text())
        data["games"][0]["wire_ticks"].remove(4)
        path.write_text(json.dumps(data))
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Terran", 4, 12)

    def test_first_changed_order_includes_release_but_excludes_setup(self):
        a = [[[1], [2], []]]
        b = [[[], [], [3]]]
        (row,) = compare(self.inputs, a, b)
        self.assertEqual(row["changed"], 2)
        self.assertEqual(row["first"], {"tick": 8, "baseline": [2], "candidate": []})
        self.assertEqual(row["baseline_commands"], 1)
        self.assertEqual(row["candidate_commands"], 1)
        (row,) = compare(self.inputs, a, a)
        self.assertEqual(row["changed"], 0)
        self.assertIsNone(row["first"])

    def test_missing_output_is_an_error(self):
        with self.assertRaises(ValueError):
            compare(self.inputs, [[[], [], []]], [[[]]])
        with self.assertRaises(ValueError):
            compare(self.inputs, [], [])


if __name__ == "__main__":
    unittest.main()
