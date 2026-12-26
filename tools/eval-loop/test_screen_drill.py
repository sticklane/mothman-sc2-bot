import unittest
from dataclasses import replace
from unittest.mock import patch

from screen_drill import (
    AMBUSH,
    ASSAULT,
    CASES,
    END,
    START,
    ambush,
    approach,
    check_positions,
    rally,
    rally_contact,
    ramp,
    review,
    scenario,
    support_contact,
)


class ScreenTest(unittest.TestCase):
    def test_rally_separates_support_changes_from_the_following_wave(self):
        late = rally("late")
        self.assertEqual(rally("lings"), late[:4])
        self.assertEqual(rally("solo"), late[:1] + late[3:])
        for key in ("near", "middle"):
            self.assertEqual(rally(key)[0], late[0])
            self.assertNotEqual(rally(key)[1:3], late[1:3])
            self.assertEqual(rally(key)[3:], late[3:])
        for key, count in (("thin", 1), ("four", 4), ("crowd", 5)):
            self.assertEqual(
                rally(key), late[:3] + [late[3] | {"count": count}] + late[4:]
            )

    def test_count_distinct_shooters_before_loss(self):
        def frame(tick, first, second):
            return {
                "tick": tick,
                "units": [
                    [1, False, 110, 0, 0, 145, first],
                    [2, False, 110, 0, 0, 145, second],
                    [3, True, 110, 0, 0, 145, second],
                    [4, False, 105, 0, 0, 35, first],
                ],
            }

        frames = [frame(4, 0, 0), frame(8, 8, 0), frame(12, 4, 0), frame(16, 10, 8)]
        self.assertEqual(
            rally_contact(frames, [(5, 2, "Roach"), (15, 1, "Roach")]),
            {
                "first_shot_loops": [8, 16],
                "first_roach_loss": 15,
                "shooters_before_first_loss": 1,
            },
        )
        self.assertEqual(rally_contact(frames, [])["shooters_before_first_loss"], 2)

    def test_ambush_changes_one_part_of_the_fight_at_a_time(self):
        late = ambush("late")
        self.assertTrue(AMBUSH.wait_for_support)
        self.assertFalse(AMBUSH.support)
        self.assertEqual(ambush("alone"), late[:-1])
        self.assertEqual(ambush("lone"), late[:2] + late[-1:])
        for key in ("near", "middle"):
            self.assertEqual(ambush(key)[:-1], late[:-1])
            self.assertNotEqual(ambush(key)[-1]["dx"], late[-1]["dx"])
        self.assertEqual(ambush("pursuit")[3]["kind"], 107)
        self.assertEqual(ambush("pursuit")[4]["count"], 10)
        with self.assertRaises(ValueError):
            ambush("bad")

    def test_arrival_is_first_nearby_observation_not_first_order(self):
        observations = [
            {"tick": 4},
            {
                "tick": 8,
                "units": [
                    [1, False, 105, 0, 0],
                    [2, True, 110, 9, 0],
                    [3, True, 104, 4, 0],
                ],
            },
            {"tick": 12, "units": [[1, False, 105, 1, 0], [2, True, 110, 9, 0]]},
        ]
        kills = [
            (7, 2, "Roach"),
            (8, 1, "Roach"),
            (12, 1, "Roach"),
            (15, 1, "Zergling"),
        ]
        self.assertEqual(
            support_contact(observations, kills),
            {
                "first_roach_loss": 8,
                "first_ling_near_defenders": 12,
                "roach_losses_before_support": 1,
            },
        )
        self.assertIsNone(
            support_contact(observations[:2], kills)["roach_losses_before_support"]
        )

    def test_ramp_control_keeps_the_march_and_changes_the_defense(self):
        full, thin = ramp("ramp"), ramp("thin")
        self.assertEqual(full[:-2], thin[:-1])
        self.assertEqual(sum(w["count"] for w in full if w["ally"]), 13)
        self.assertEqual([w["count"] for w in full if not w["ally"]], [12, 3])
        self.assertEqual(thin[-1], full[-2] | {"count": 3})
        with self.assertRaises(ValueError):
            ramp("unknown")

    def test_neighbors_change_only_the_first_contact(self):
        base = scenario("column")
        for key, offset in [("near", 1), ("back", -1)]:
            self.assertEqual(
                scenario(key),
                [
                    w | {"dx": w["dx"] + offset}
                    if not w["ally"] and w["tick"] == START
                    else w
                    for w in base
                ],
            )
        for key in CASES:
            self.assertTrue(all(START <= w["tick"] < END for w in scenario(key)))
        with self.assertRaises(ValueError):
            scenario("unknown")

    def test_tracker_must_confirm_the_proposed_tank(self):
        report = {
            "binary_sha256": "bin",
            "map_sha256": "map",
            "siege": {"waves": scenario("column")},
            "seed": 5227978,
            "end_tick": END,
            "loop_limit": END,
            "result": "Limit",
            "race": "Terran",
            "opponent": "Protoss",
            "support_tech": True,
            "wait_for_support": True,
            "stats": {"rejected": {}, "delayed_errors": {}},
        }
        g = {
            "end": END,
            "bases": {"1": ["T", 141, 137]},
            "born": [(START + 1, 2, "SiegeTankSieged", 103, 127, 1)],
        }
        with (
            patch("screen_drill.sha256", side_effect=["bin", "map"]),
            patch("screen_drill.replay", return_value=g),
            self.assertRaisesRegex(ValueError, "missing wave"),
        ):
            review(report, "column", None, None)

    def test_assault_controls(self):
        pair = approach("pair")
        self.assertEqual([w["kind"] for w in pair[:3]], [32, 32, 105])
        self.assertEqual(approach("one"), pair[:1] + pair[2:])
        self.assertEqual(approach("thin"), pair[:-1])
        for key in ("near", "far"):
            shifted = approach(key)
            self.assertNotEqual(shifted[1]["dx"], pair[1]["dx"])
            self.assertEqual(shifted[:1] + shifted[2:], approach("one"))
        self.assertEqual(sum(w["count"] for w in pair if w["tick"] == 400), 13)

    def test_one_birth_cannot_confirm_two_overlapping_spawns(self):
        wave = approach("pair")[0]
        drill = replace(ASSAULT, waves=lambda _: [wave, wave])
        game = {
            "bases": {"1": ["Z", 42, 40]},
            "born": [(241, 2, "SiegeTankSieged", 147, 123, 1)],
        }
        with self.assertRaisesRegex(ValueError, "missing wave"):
            check_positions(game, drill, "pair")
