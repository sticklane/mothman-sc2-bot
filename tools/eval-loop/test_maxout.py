import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from maxout import markdown, run_cell
from native_opening import sha256
from test_maxout_review import host


class DrillTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        out = Path(folder.name)
        binary, map_path = out / "maxout", out / "map.SC2Map"
        replay = out / "T-v-Z.SC2Replay"
        for p in (binary, map_path, replay):
            p.write_bytes(p.name.encode())
        policy = {"gas": True, "expand": True}
        case = {
            "id": "T-v-Z",
            "policy": policy,
            "race": "Terran",
            "opponent": "Zerg",
            "profile": "T",
        }
        self.args = (case, binary, map_path, out, 321, 8, True)
        terminal = {"used": 200, "cap": 200, "enemy": 0}
        self.game = {
            "case": case,
            "host": {
                **host({"enemy": 0}, {"used": 199, "cap": 200, "enemy": 0}, terminal),
                **policy,
                "mode": "host",
                "maxout": True,
                "seed": 321,
                "caps": [540, 260, 900],
                "race": "Terran",
                "requested": "Terran",
                "opponent_requested": "Zerg",
                "loop_limit": 8,
                "result": "Maxed",
                "purchases": [],
                "stats": {"rejected": {}, "delayed_errors": {}},
            },
            "guest": {"mode": "idle", "requested": "Zerg", "end_tick": 8, "actions": 0},
            "map": map_path.name,
            "map_sha256": sha256(map_path),
            "binary_sha256": sha256(binary),
            "replay_path": str(replay),
            "replay_sha256": sha256(replay),
        }
        self.trace = out / "T-v-Z.json"

    def review(self):
        self.trace.write_text(json.dumps(self.game))
        return run_cell(*self.args)

    @patch("maxout.maxout_duel.run")
    def test_cached_game_and_failed_maxout(self, launch):
        with self.assertRaises(FileNotFoundError):
            run_cell(*self.args)
        row = self.review()
        self.assertEqual(row["first_used_200"], 8)
        self.assertEqual(row["last_slot_wait"]["total_loops"], 4)
        self.assertIn("T-v-Z.SC2Replay", markdown([row]))
        self.game["host"]["result"] = "Limit"
        self.game["host"]["checkpoints"][-1]["used"] = 199
        self.assertIn("0 of 1", markdown([self.review()]))
        launch.assert_not_called()

    def test_invalidating_stale_and_contaminated_games(self):
        h = self.game["host"]
        for key, value in (
            ("seed", 999),
            ("opponent_requested", "Terran"),
            ("rush_goal", True),
        ):
            with (
                self.subTest(key=key),
                patch.dict(h, {key: value}),
                self.assertRaises(ValueError),
            ):
                self.review()
        h["checkpoints"][1]["used"] = 200
        with self.assertRaisesRegex(ValueError, "first observed"):
            self.review()
        Path(self.game["replay_path"]).write_bytes(b"different")
        with self.assertRaisesRegex(ValueError, "inputs or replay changed"):
            self.review()
