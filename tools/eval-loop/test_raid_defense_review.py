import unittest
from copy import deepcopy
from unittest.mock import patch

from raid_defense_review import review


def sample(tag, enemy, kind, x, hp=40):
    return [tag, enemy, kind, x, 0, hp, 0, None]


def match():
    def units(tick):
        rows = [
            sample(1, False, 59, 0),
            sample(2, False, 59, 20),
            sample(3, False, 84, 10),
        ]
        if tick in (8, 12, 20):
            rows.append(sample(4, True, 49, 11, 40 if tick != 12 else 35))
        if tick >= 12:
            rows.append(sample(5, False, 74, 12, 50 if tick == 12 else 45))
        return rows

    return {
        "race": "Protoss",
        "opponent": "Terran",
        "player_id": 1,
        "end_tick": 460,
        "score": {"collected_minerals": 100, "collected_vespene": 50},
        "checkpoints": [
            {"tick": 4, "bases": [{"base": 2, "assigned": 15}]},
            {"tick": 240, "bases": [{"base": 2, "assigned": 13}]},
        ],
        "study": {
            "start": 4,
            "frames": [
                {
                    "tick": t,
                    "digest": "same",
                    "neutral_tags": "same",
                    "commands": [],
                    "units": units(t),
                }
                for t in range(0, 461, 4)
            ],
        },
    }


def attack(ability=23, code=1):
    return {"ability": ability, "code": code, "tags": [5], "target": 4}


class RaidDefenseReviewTests(unittest.TestCase):
    def test_new_group_id_is_not_a_different_accepted_order(self):
        a, b = match(), match()
        a["study"]["frames"][2]["commands"] = [attack() | {"source": 2}]
        b["study"]["frames"][2]["commands"] = [attack() | {"source": 5}]
        self.assertNotIn("commands", review(a, b)["first_differences"])
        b["study"]["frames"][3]["commands"] = [attack(ability=16) | {"source": 5}]
        self.assertEqual(review(a, b)["first_differences"]["commands"]["tick"], 12)

    def test_unique_nearest_site_and_fog_without_false_damage(self):
        control = match()
        candidate = deepcopy(control)
        candidate["study"]["frames"][2]["commands"] = [
            attack(ability=None),
            attack(code=9),
        ]
        candidate["study"]["frames"][3]["commands"] = [attack()]
        candidate["score"]["collected_minerals"] = 125
        result = review(control, candidate)
        self.assertTrue(result["matched_through_first_accepted_order_change"])
        self.assertEqual(result["first_differences"]["commands"]["tick"], 12)
        main, natural = result["after"]["sites"]
        self.assertIsNone(main["first_contact_tick"])
        self.assertEqual(main["samples"]["end"]["observed_probes"], 1)
        self.assertEqual(natural["first_contact_tick"], 8)
        self.assertEqual(natural["first_defender_delay_loops"], 4)
        self.assertEqual(natural["first_observed_reaper_damage"]["tick"], 12)
        self.assertEqual(natural["first_observed_defender_damage"]["tick"], 16)
        self.assertEqual(natural["first_accepted_attack_on_reaper"]["tick"], 12)
        self.assertEqual(natural["samples"]["224"]["visible_reapers"], [])
        self.assertEqual(natural["samples"]["448"]["tick"], 456)
        self.assertEqual(
            natural["samples"]["0"]["mining_assignments_at_checkpoint"]["tick"], 4
        )
        self.assertEqual(
            natural["samples"]["224"]["mining_assignments_at_checkpoint"]["assigned"],
            15,
        )
        self.assertEqual(
            natural["samples"]["448"]["mining_assignments_at_checkpoint"]["assigned"],
            13,
        )
        self.assertEqual(natural["samples"]["end"]["observed_probes"], 0)
        self.assertIsNone(result["after"]["replay_tracker"])
        self.assertEqual(
            result["net_collection_candidate_minus_control"]["minerals"], 25
        )

    @patch("raid_defense_review.lobby_seed", side_effect=[101, 202])
    @patch("raid_defense_review.replay")
    def test_structure_losses_use_tracker_and_rate_is_gamewide(self, replay, seed):
        arm = {**match(), "replay_path": "fixture.SC2Replay"}
        death = [24, 1, "Nexus", 10, 0, "Reaper", True]
        replay.return_value = (
            {"kills": [death, [20, 1, "Probe", 12, 0, "Reaper", False]]},
            [
                {
                    "_event": "Tracker.SPlayerStatsEvent",
                    "_gameloop": 16,
                    "m_playerId": 1,
                    "m_stats": {"m_scoreValueMineralsCollectionRate": 400},
                }
            ],
        )
        report = review(arm, arm)
        self.assertFalse(report["same_verified_lobby_seed"])
        self.assertEqual(report["comparison"], "independent runs")
        sites = report["before"]["sites"]
        self.assertEqual(sites[0]["enemy_credited_structure_losses"], [death])
        self.assertEqual(sites[1]["enemy_credited_structure_losses"], [])
        self.assertEqual(
            sites[1]["samples"]["224"]["enemy_credited_probe_losses_since_contact"], 1
        )
        self.assertEqual(
            sites[1]["samples"]["end"]["gamewide_collection_rate_at_or_before"]["tick"],
            16,
        )

    def test_same_frame_drift_disqualifies_match(self):
        control = match()
        candidate = deepcopy(control)
        candidate["study"]["frames"][3].update(digest="different", commands=[attack()])
        result = review(control, candidate)
        self.assertFalse(result["matched_through_first_accepted_order_change"])
        self.assertEqual(result["first_differences"]["digest"], 12)

    @patch("raid_defense_review.lobby_seed", return_value=100)
    @patch("raid_defense_review.replay")
    def test_shared_samples_use_earliest_either_arm_and_common_end(self, replay, seed):
        def with_contact(contact, end):
            arm = {**match(), "replay_path": "fixture.SC2Replay", "end_tick": end}
            arm["study"]["frames"] = [
                {
                    "tick": tick,
                    "digest": "same",
                    "neutral_tags": "same",
                    "commands": [],
                    "units": [sample(1, False, 59, 0), sample(2, False, 59, 20)]
                    + ([sample(4, True, 49, 20)] if tick == contact else []),
                }
                for tick in range(0, end + 1, 4)
            ]
            return arm

        replay.return_value = (
            {
                "kills": [
                    [tick, 1, "Probe", 20, 0, "Reaper", False]
                    for tick in (24, 28, 200, 400, 740)
                ]
            },
            [],
        )
        result = review(with_contact(300, 768), with_contact(252, 720))
        self.assertEqual(seed.call_count, 2)
        self.assertEqual(
            result["shared_sample_ticks"],
            {"-224": 28, "0": 252, "224": 476, "448": 700, "end": 720},
        )
        for arm in ("before", "after"):
            site = result[arm]["sites"][1]
            shared = site["shared_samples"]
            self.assertEqual(
                [shared[key]["tick"] for key in ("-224", "0", "224", "448", "end")],
                [28, 252, 476, 700, 720],
            )
            self.assertEqual(
                [
                    row["enemy_credited_probe_losses_since_shared_start"]
                    for row in shared.values()
                ],
                [1, 2, 3, 3, 3],
            )
        self.assertEqual(result["before"]["sites"][1]["samples"]["0"]["tick"], 300)
        self.assertEqual(result["after"]["sites"][1]["samples"]["0"]["tick"], 252)
        self.assertEqual(
            result["before"]["sites"][1]["shared_samples"]["0"]["visible_reapers"], []
        )
        self.assertEqual(
            len(result["after"]["sites"][1]["shared_samples"]["0"]["visible_reapers"]),
            1,
        )

    def test_shared_samples_leave_unavailable_pre_contact_tick_blank(self):
        report = match()
        result = review(report, report)
        self.assertIsNone(result["shared_sample_ticks"]["-224"])
        sites = result["before"]["sites"]
        self.assertIsNone(sites[1]["shared_samples"]["-224"])
        self.assertEqual(sites[0]["shared_samples"]["0"]["tick"], 8)
        self.assertIsNone(
            sites[0]["shared_samples"]["0"][
                "enemy_credited_probe_losses_since_shared_start"
            ]
        )
