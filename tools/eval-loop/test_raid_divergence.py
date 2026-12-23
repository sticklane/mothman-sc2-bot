import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from raid_divergence import compare, compare_files
from reload_drill import scenario


def frame(tick, cd=0, *commands):
    return {
        "tick": tick,
        "units": [
            [10, False, 45, 33, 138, 45, 0],
            [20, False, 48, 80, 89, 45, cd],
        ],
        "commands": list(commands),
    }


class DivergenceTest(unittest.TestCase):
    def test_cooldown_precedes_different_move_without_changing_home(self):
        move = {"tags": [20], "ability": 16, "point": [82, 89], "queue": False}
        a = [frame(52, 13), frame(56, 9, move)]
        b = [frame(52, 14), frame(56, 10, dict(move, queue=True))]
        result = compare(a, b, scenario("roadlings-nw"))
        self.assertFalse(any(result["home"].values()))
        front = result["front"]
        self.assertEqual(
            front["first_observation_difference"],
            {"tick": 52, "changes": {"cooldown": [[20, 13, 14]]}},
        )
        self.assertEqual(front["first_command_difference"]["tick"], 56)

    def test_camera_is_ignored_and_group_orders_are_split_by_location(self):
        a = frame(
            12, 0, {"tags": [], "point": [10, 12]}, {"tags": [10, 20], "ability": 23}
        )
        b = frame(12, 0, {"tags": [20], "ability": 23})
        result = compare([a], [b], scenario("roadraid-nw"))
        self.assertFalse(any(result["front"].values()))
        cmd = result["home"]["first_command_difference"]["control"][0]
        self.assertEqual(cmd["tags"], [10])
        self.assertEqual(cmd["ability"], 23)

    def test_missing_actors_and_invalid_clocks(self):
        a, b = frame(4), frame(4)
        b["units"].pop()
        result = compare([a], [b], scenario("drones-nw"))
        self.assertEqual(list(result), ["home"])
        changes = result["home"]["first_observation_difference"]["changes"]
        self.assertEqual(changes["tags"], [[20], []])
        with self.assertRaises(ValueError):
            compare([a], [frame(8)], scenario("drones-nw"))
        with self.assertRaises(ValueError):
            compare([a], [], scenario("drones-nw"))

    @patch("raid_divergence.frames", return_value=[frame(4)])
    @patch("raid_divergence.review")
    def test_requested_seed_is_distinct_from_replay_and_checks_shadow(self, review, _):
        with TemporaryDirectory() as tmp:
            paths = [Path(tmp) / name / "drones-nw.json" for name in ("a", "b")]
            for path in paths:
                path.parent.mkdir()
                path.write_text(
                    json.dumps({"host": {"study": {"start": 4}, "loop_limit": 480}})
                )
                path.with_suffix(".raid").write_text(
                    json.dumps(scenario(path.stem, 40))
                )
            a = {
                "settings": {"seed": 6795},
                "binary": "a",
                "lobby_seed": 123,
                "locations": {},
            }
            b = dict(a, binary="b", lobby_seed=456)
            review.side_effect = [a, b]
            result = compare_files(*paths)
            self.assertEqual(result["start"], 40)
            self.assertFalse(result["same_lobby_seed"])
            self.assertEqual(result["lobby_seeds"], [123, 456])
            review.side_effect = [dict(a, shadow={"binary_sha256": "c"}), b]
            with self.assertRaisesRegex(ValueError, "shadow"):
                compare_files(*paths)
            review.side_effect = [a, dict(b, settings={"seed": 1})]
            with self.assertRaisesRegex(ValueError, "settings"):
                compare_files(*paths)


if __name__ == "__main__":
    unittest.main()
