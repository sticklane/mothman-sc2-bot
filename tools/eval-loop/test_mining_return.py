import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from mining_return import review, summary
from observe_workers import stage, ticks


class Recovery(unittest.TestCase):
    def setUp(self):
        self.site = {"seq": 1, "tick": 500, "xy": [10, 10]}
        self.game = {
            "entry": "bot",
            "mid": 22,
            "result": "win",
            "side": 2,
            "contacts": [self.site],
            "sha": hashlib.sha256(b"replay").hexdigest(),
        }
        self.frames = []
        self.tag = 2**34 + 2
        for t in ticks([self.site]):
            x = 10 if t < 500 else 37
            order = 298 if t < 456 else 16 if t < 500 else 0
            self.frames.append(
                {
                    "tick": t,
                    "minerals": [[5, 10, 11], [9, 38, 10]],
                    "halls": [[22, 10, 10], [23, 39, 10]],
                    "enemies": [],
                    "workers": [[self.tag, x, 10, order, 5, []]],
                }
            )

    def row(self):
        (row,) = review({"game": self.game, "frames": self.frames})
        return row

    def test_idle_at_new_line(self):
        row = self.row()
        self.assertEqual(row["workers"][0]["tag"], self.tag)
        self.assertEqual(row["workers"][0]["arrived"], 500)
        stats = summary([row])
        self.assertEqual(stats["no_mineral_order_by_10s"], 1)
        self.assertEqual(stats["idle_10s"], 1)
        for f in self.frames:
            f["enemies"] = [[48, 37, 10, 42]]
        self.assertEqual(summary([self.row()])["idle_10s"], 0)

    def test_existing_cargo_and_gas_orders(self):
        for f in self.frames:
            if f["tick"] >= 500:
                f["workers"][0][3:] = [298, 1234, [271] if f["tick"] == 500 else []]
        w = self.row()["workers"][0]
        self.assertIsNone(w["mineral_order"])
        self.assertIsNone(w["pickup"])
        self.assertIsNone(w["cargo_cleared_near_hall"])
        for f in self.frames:
            if f["tick"] >= 550:
                f["workers"][0][3:] = [298, 9, [271] if 600 <= f["tick"] < 650 else []]
        w = self.row()["workers"][0]
        self.assertLess(w["mineral_order"], w["pickup"])
        self.assertLess(w["pickup"], w["cargo_cleared_near_hall"])

    def test_lost_tag_censors_even_if_low_bits_match(self):
        for f in self.frames:
            if 560 <= f["tick"] < 600:
                f["workers"][0][0] = 2
        stats = summary([self.row()])
        self.assertEqual(stats["censored_before_10s"], 1)
        self.assertEqual(stats["idle_10s"], 0)
        self.assertEqual(stats["no_mineral_order_by_10s"], 0)

    def test_stays_at_original_line(self):
        for f in self.frames:
            f["workers"][0][1] = 10
        self.assertIsNone(self.row()["workers"][0]["arrived"])

    def test_missing_contact(self):
        self.frames = [f for f in self.frames if f["tick"] != 500]
        with self.assertRaisesRegex(ValueError, "missing contact"):
            self.row()

    def test_stage_checks_replay_content(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "contacts.json").write_text(json.dumps({"games": [self.game]}))
            source = root / "replay-review-test"
            source.mkdir()
            path = source / "22.SC2Replay"
            path.write_bytes(b"wrong")
            with self.assertRaisesRegex(ValueError, "no matching replay"):
                stage(root, root, root / "inputs")
            path.write_bytes(b"replay")
            stage(root, root, root / "inputs")
            self.assertEqual((root / "inputs/22.SC2Replay").read_bytes(), b"replay")
