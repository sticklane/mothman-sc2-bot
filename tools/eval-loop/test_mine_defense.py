import gzip
import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from mine_defense import compare, scenarios, stage, worker_orders


class MineDefenseTests(unittest.TestCase):
    def test_variants(self):
        short = list(scenarios())
        long = list(scenarios(long=True))
        self.assertEqual(len({s["id"] for s in short}), 9)
        for a, b in zip(short, long, strict=True):
            self.assertEqual(a["p1_units"], b["p1_units"])
            self.assertEqual(a["p2_units"][0], b["p2_units"][0])
            self.assertGreater(b["max_loops"], a["max_loops"])
            self.assertEqual(a["p2_units"] != b["p2_units"], a["id"].endswith("two"))

    def test_fixed_end_and_mining_duration_are_separate(self):
        row = {
            "map": "m",
            "build": 1,
            "base": [33, 138],
            "spawns": [[70, 1, "SCV", 32, 133]],
            "duration": 676,
        }
        self.assertEqual(compare(row, row), {})
        self.assertEqual(set(compare(row, dict(row, duration=680))), {"duration"})
        self.assertIn("spawns", compare(row, dict(row, spawns=[])))

    def test_player_orders_only_from_matching_replay(self):
        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            spec = next(scenarios())
            replay = folder / spec["id"] / "replays" / "game.SC2Replay"
            replay.parent.mkdir(parents=True)
            replay.write_bytes(b"test game")
            stage(folder, [spec])
            game = json.loads((folder / "in/contacts.json").read_text())["games"][0]
            frames = [{"tick": tick, "units": []} for tick in game["sample_ticks"]]
            frames[-1]["units"] = [
                [i, side, "Probe", *([0] * 11), [[ability, 0]]]
                for i, (side, ability) in enumerate([(0, 298), (0, 23), (1, 298)])
            ]
            with gzip.open(folder / "out/0.json.gz", "wt") as stream:
                json.dump({"game": game, "frames": frames, "build": 1}, stream)
            self.assertEqual(
                worker_orders(folder, replay, 1, 672),
                {"loop": 672, "workers": 2, "mining_orders": 1},
            )
            with self.assertRaises(ValueError):
                worker_orders(folder, replay, 1, 1120)
            replay.write_bytes(b"different game")
            with self.assertRaises(ValueError):
                worker_orders(folder, replay, 1, 672)
