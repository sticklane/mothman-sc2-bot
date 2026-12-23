import copy
import unittest
from unittest.mock import patch

from batch_review import compare
from pool_review import MIN_TICK


def fixture():
    roster = [[i, False, 105, 1, 1, 35, 0, None] for i in range(1, 11)]
    end = MIN_TICK + 8
    samples = [
        {"tick": t, "commands": [], "digest": "abc", "neutral_tags": "n", "units": []}
        for t in range(0, end + 1, 4)
    ]
    samples[-3]["units"] = roster
    samples[-2]["units"] = roster + [[11, False, 105, 1, 1, 35, 0, None]]
    base = {
        "study": {"start": MIN_TICK, "frames": samples},
        "twelve_pool": True,
        "batch_waves": False,
        "player_id": 1,
        "loop_limit": end,
        "end_tick": end,
        "result": "Limit",
        "race": "Zerg",
        "opponent": "Protoss",
        "map": "Map",
        "seed": 123,
        "stats": {
            "rejected": {},
            "delayed_errors": {},
            "cheese_launch": {"tick": MIN_TICK, "ordered_lings": 9, "live_lings": 10},
        },
        "replay_path": "game",
        "binary_sha256": "b",
        "replay_sha256": "r",
        "opening_exit": None,
    }
    batch = copy.deepcopy(base)
    batch["batch_waves"] = True
    samples[-2]["commands"].append(
        {
            "source": 2,
            "tags": [11],
            "target": None,
            "ability": 23,
            "action": "UnitCommand { ability: 23, target: Point { x: 10, y: 11 } }",
            "code": 1,
        }
    )
    return base, batch


@patch("batch_review.replay", return_value={"patch": "v", "bases": {}, "kills": []})
@patch("batch_review.lobby_seed", return_value=88)
class BatchReview(unittest.TestCase):
    def test_checks_observations_and_original_roster(self, seed, replay):
        base, batch = fixture()
        self.assertEqual(compare(base, batch)["first_change"]["tick"], MIN_TICK + 4)
        base["study"]["frames"][-2]["commands"][0]["tags"] = [10]
        with self.assertRaisesRegex(ValueError, "original member"):
            compare(base, batch)
        batch["study"]["frames"][10]["digest"] = "different"
        with self.assertRaisesRegex(ValueError, "observation"):
            compare(base, batch)

    def test_checks_real_seed_and_flags(self, seed, replay):
        base, batch = fixture()
        seed.side_effect = [123, 456]
        with self.assertRaisesRegex(ValueError, "seeds"):
            compare(base, batch)
        with self.assertRaisesRegex(ValueError, "clean"):
            compare(base, batch | {"batch_waves": False})
