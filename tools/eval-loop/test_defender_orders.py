import hashlib
import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from defender_orders import compare, stage


class DefenderOrderTests(unittest.TestCase):
    def test_staging_checks_identity_and_preserves_the_original_window(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "trial"
            folder = src / "in"
            folder.mkdir(parents=True)
            (folder / "7.SC2Replay").write_bytes(b"game")
            game = {
                "side": 1,
                "mid": 7,
                "sample_ticks": [0, 4, 8, 12],
                "sha": hashlib.sha256(b"game").hexdigest(),
            }
            manifest = folder / "contacts.json"
            manifest.write_text(json.dumps({"games": [game]}))
            stage(root / "study", [src], 4, 10)
            copy = json.loads((root / "study/in/contacts.json").read_text())["games"][0]
            self.assertEqual(copy["wire_ticks"], [4, 8])
            self.assertEqual(copy["mid"], 0)
            self.assertEqual(json.loads(manifest.read_text())["games"], [game])
            with self.assertRaises(ValueError):
                stage(root / "bad", [src, src], 0, 12)
            (folder / "7.SC2Replay").write_bytes(b"different")
            with self.assertRaises(ValueError):
                stage(root / "bad", [src], 0, 12)

    def test_compare_by_tag_and_count_shared_click_once_per_frame(self):
        before = [{"tag": i, "hp": 5, "actions": []} for i in (1, 2)]
        after = [dict(u, actions=[["batch-move", 0, 1, 2]]) for u in reversed(before)]

        def run(units):
            return [
                {"folder": "x", "tick": 4, "units": units},
                {"folder": "x", "tick": 8, "units": []},
            ]

        keys = [("x", 4, "sha"), ("x", 8, "sha")]
        first = run(before)
        self.assertFalse(compare(first, run(before[::-1]), keys)["changes"])
        result = compare(first, run(after), keys)
        self.assertEqual(len(result["changes"]), 2)
        self.assertEqual(result["changed_frames"], 1)
        self.assertEqual(result["with_defenders"], 1)
        self.assertEqual(result["frames"], 2)
        for other in (
            first[:1],
            first[::-1],
            run([]),
            run([after[0]] * 2),
            run([dict(after[0], hp=6), after[1]]),
        ):
            with self.assertRaises(ValueError):
                compare(first, other, keys)
