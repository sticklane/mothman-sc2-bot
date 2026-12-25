import unittest
from unittest.mock import patch

from native_match import validate_loss_trace
from opening_resilience import (
    applicable_cases,
    arrival,
    combat_outcome,
    common_checkpoint,
    fault,
    milestones,
    mining,
    opening_result,
    repeat_losses,
    same_attack,
    verify_prefix,
    verify_repeat,
    worker_recovery,
)

INIT = "SUnitInitEvent"
BORN = "SUnitBornEvent"
DONE = "SUnitDoneEvent"
DIED = "SUnitDiedEvent"


class OpeningResilience(unittest.TestCase):
    def test_rebuilding_cannot_substitute_for_the_rush(self):
        def arm(exit_record):
            marine = [1, False, 48, 0, 0, 45]
            enemy = [2, True, 48, 0, 0, 45]
            return {
                "rush_goal": True,
                "race": "Terran",
                "end_tick": 4800,
                "rush": {"exit": exit_record, "goal": {"wave_units": 2}},
                "study": {
                    "frames": [
                        {"tick": 3500, "units": [marine, enemy]},
                        {"tick": 4700, "units": [marine, enemy]},
                        {"tick": 4704, "units": [marine, [3, False, 48, 0, 0, 45]]},
                    ]
                },
            }

        early = arm({"launched": {"tick": 3500}})
        late = arm({"timed_out": {"tick": 4704}})
        result = opening_result([early, early, late], True)
        self.assertTrue(result["production_recovered"])
        self.assertFalse(result["passed"])
        self.assertEqual(result["rush"][-1]["last_count"], 1)
        self.assertEqual(result["rush"][-1]["last_count_tick"], 4700)
        self.assertIsNone(result["rush"][-1]["first_full_count_tick"])
        self.assertFalse(opening_result([early, arm(None)], True)["passed"])
        self.assertFalse(opening_result([early, early], False)["passed"])
        self.assertTrue(opening_result([early, early], True)["passed"])
        self.assertTrue(opening_result([{}, {}], True)["passed"])

    def test_combat_counts_both_sides_only_through_the_comparison(self):
        with patch(
            "opening_resilience.replay",
            return_value={
                "kills": [
                    [16, 1, "SCV", 0, 0, "Zergling", False],
                    [20, 2, "Hatchery", 0, 0, "Marine", True],
                    [24, 1, "SCV", 0, 0, "Zergling", False],
                ]
            },
        ):
            result = combat_outcome({"player_id": 2}, 20)
        self.assertEqual(result["enemy"]["worker_losses"], 1)
        self.assertEqual(result["ours"]["structures"], [[20, "Hatchery"]])

    def test_cache_rejects_different_or_missing_attacks(self):
        waves = arrival("reaper")
        game = {"siege": {"waves": waves, "shelter": False}}
        self.assertTrue(same_attack(game, waves))
        self.assertFalse(same_attack(game, arrival("two-reapers")))
        self.assertFalse(same_attack(game, None))
        self.assertFalse(same_attack({}, waves))
        game["siege"]["reserve"] = True
        self.assertFalse(same_attack(game, waves))

    def test_use_the_actual_producers_construction_times(self):
        receipt = {"targets": [{"tag": 1}], "tick": 40, "verified_tick": 44}
        events = [
            (8, INIT, 1, 1, "Barracks", None),
            (41, DIED, 1, None, "", None),
            (44, INIT, 2, 1, "Barracks", None),
            (56, DONE, 2, None, "", None),
            (60, DIED, 2, None, "", None),
            (72, INIT, 3, 1, "Barracks", None),
            (84, DONE, 3, None, "", None),
            (100, BORN, 4, 1, "Marine", 3),
        ]
        self.assertEqual(
            milestones(events, 1, "Terran", "site", receipt), (72, 84, 100)
        )

    def test_compare_only_at_shared_checkpoint(self):
        def match(end):
            return {
                "checkpoints": [
                    {"tick": t, "used": t, "workers": 15} for t in range(0, end + 1, 20)
                ],
                "end_tick": end,
                "result": "Defeat" if end < 100 else "Limit",
            }

        rows = common_checkpoint([match(100), match(60), match(80)])
        self.assertEqual(rows["comparison_tick"], 60)
        self.assertEqual(rows["supply"], [60, 60, 60])
        self.assertEqual(rows["end_ticks"], [100, 60, 80])
        self.assertEqual(rows["mining"]["minerals"]["collected"], [None] * 3)
        self.assertEqual(rows["army_composition"]["arms"], [None] * 3)

    def test_composition_detects_different_armies_with_equal_unit_counts(self):
        def game(units, end):
            study = [{"tick": 0}, {"tick": 4, "units": units}]
            if end == 8:
                study.append({"tick": 8, "units": [[1, False, 48, 0, 0, 45]]})
            return {
                "checkpoints": [
                    {"tick": tick, "used": 12, "workers": 10, "army": 1}
                    for tick in range(4, end + 1, 4)
                ],
                "study": {"frames": study},
                "end_tick": end,
                "result": "Limit",
            }

        before = game([[1, False, 51, 0, 0, 95]], 8)
        after = game(
            [
                [1, False, 48, 0, 0, 12],
                [2, False, 45, 0, 0, 45],  # SCV
                [3, False, 21, 0, 0, 300],  # Barracks
                [4, True, 105, 0, 0, 35],  # Zergling
                [5, False, 51, 0, 0, 0],  # Dead Marauder
                [6, True, 99999, 0, 0, 10],  # Unknown type
            ],
            4,
        )
        result = common_checkpoint([before, after])
        self.assertEqual(result["comparison_tick"], 4)
        self.assertEqual(result["army_units"], [1, 1])
        comparison = result["army_composition"]
        self.assertEqual(
            comparison["ours_change_vs_previous"],
            [
                {
                    "unit_counts": {"Marauder": -1, "Marine": 1},
                    "known_replacement_value": -75,
                }
            ],
        )
        ours = comparison["arms"][1]["ours"]
        self.assertEqual(
            ours["by_type"],
            {
                "Marine": {
                    "count": 1,
                    "observed_health_and_shields": 12,
                    "known_replacement_value": 50,
                }
            },
        )
        enemy = comparison["arms"][1]["observed_enemy"]
        self.assertEqual(enemy["by_type"]["Zergling"]["known_replacement_value"], 25)
        self.assertEqual(enemy["unclassified_type_ids"], {99999: 1})

    def test_mining_measures_each_hit_and_keeps_gains(self):
        def game(minerals, gas):
            return {
                "end_tick": 100,
                "player_id": 1,
                "score": {
                    "player_id": 1,
                    "collected_minerals": minerals,
                    "collected_vespene": gas,
                },
            }

        games = [game(100, 0), game(75, 4), game(80, 0)]
        rows = mining(games, 100)
        self.assertEqual(rows["minerals"]["collected"], [100, 75, 80])
        self.assertEqual(rows["minerals"]["shortfall_vs_previous"], [25, -5])
        self.assertEqual(rows["vespene"]["shortfall_vs_previous"], [-4, 4])
        games[0]["end_tick"] = 104
        games[2]["score"]["player_id"] = 2
        rows = mining(games, 100)
        self.assertEqual(rows["minerals"]["collected"], [None, 75, None])
        self.assertEqual(rows["minerals"]["shortfall_vs_previous"], [None, None])

    def test_repeat_checks_the_exact_new_site_and_parallel_producers(self):
        def receipt(tick, tags):
            return {
                "tick": tick,
                "observed_tick": tick,
                "verified_tick": tick + 4,
                "kind": 21,
                "builder": False,
                "count": len(tags),
                "targets": [{"tag": tag, "kind": 21, "progress": 0.6} for tag in tags],
            }

        first = receipt(40, [1])
        last = receipt(712, [2, 3])
        samples = [
            {"tick": t, "commands": [], "digest": "d", "units": []}
            for t in range(0, 721, 4)
        ]
        samples[178]["units"] = [
            [tag, enemy, kind, 0, 0, 300]
            for tag, enemy, kind in [
                (2, False, 21),
                (3, False, 21),
                (5, True, 21),
                (6, False, 18),
            ]
        ]
        single = {
            "losses": [first],
            "study": {"start": 4, "frames": samples},
            "race": "Terran",
            "player_id": 1,
            "loop_limit": 720,
            "end_tick": 720,
            "result": "Limit",
        }
        game = {**single, "losses": [first, last]}
        events = [
            (8, INIT, 1, 1, "Barracks", None),
            (12, INIT, 2, 1, "Barracks", None),
            (41, DIED, 1, None, "", None),
            (80, INIT, 3, 1, "Barracks", None),
            (713, DIED, 2, None, "", None),
            (713, DIED, 3, None, "", None),
        ]
        self.assertEqual(repeat_losses(single, 40)[1]["count"], 2)
        verify_repeat(single, game, events, 40)
        with self.assertRaisesRegex(ValueError, "tracker"):
            verify_repeat(single, game, events[:-1], 40)
        with self.assertRaisesRegex(ValueError, "new foundation"):
            verify_repeat(single, game, events[:3], 40)
        with self.assertRaisesRegex(ValueError, "tracker"):
            verify_repeat(single, game, events[:2] + events[3:], 40)
        game["losses"][1] = receipt(712, [2, 5])
        with self.assertRaisesRegex(ValueError, "missed"):
            verify_repeat(single, game, events, 40)
        samples[178]["units"] = []
        with self.assertRaisesRegex(ValueError, "no production"):
            repeat_losses(single, 40)

    def test_pin_random_before_skipping_a_builder_case(self):
        opening = {"requested": "Random", "race": "Protoss"}
        cases = ["site", "tech", "builder"]
        self.assertEqual(applicable_cases(opening, cases), ["site", "tech"])
        with self.assertRaisesRegex(ValueError, "Expected Random to draw Terran"):
            applicable_cases(opening, cases, "Terran")
        self.assertEqual(
            applicable_cases({**opening, "race": "Terran"}, cases, "Terran"),
            ["site", "builder"],
        )
        self.assertEqual(
            applicable_cases({**opening, "requested": "Protoss"}, cases, "Terran"),
            ["site", "tech"],
        )

    def test_only_a_new_completed_producer_and_its_unit_count(self):
        receipt = {"targets": [{"tag": 2**32 + 1}], "tick": 40, "verified_tick": 44}
        events = [
            (8, INIT, 1, 1, "Barracks", None),
            (10, INIT, 2, 1, "Barracks", None),
            (41, DIED, 1, None, "", None),
            (42, INIT, 3, 1, "Barracks", None),
            (44, DONE, 2, None, "", None),
            (48, BORN, 7, 1, "Marine", 2),
        ]

        def score():
            return milestones(events, 1, "Terran", "site", receipt)

        self.assertEqual(score(), (42, None, None))
        events.extend([(56, DONE, 3, None, "", None), (60, BORN, 8, 1, "Marine", 2)])
        self.assertEqual(score(), (42, 56, None))
        events.append((64, BORN, 9, 1, "Marine", 3))
        self.assertEqual(score(), (42, 56, 64))
        events.pop(2)
        with self.assertRaisesRegex(ValueError, "tracker"):
            score()

    def test_restore_paid_site_and_verify_loss_receipt(self):
        request = fault("Terran", "builder", 40)
        row = {
            **request,
            "targets": [{"tag": 5, "kind": 45, "progress": 1}],
            "verified_tick": 44,
            "observed_tick": 40,
        }
        with self.assertRaisesRegex(ValueError, "unfinished"):
            validate_loss_trace({"losses": [row]}, [request])
        row["foundation"] = {"tag": 3, "kind": 21, "progress": 0.4}
        validate_loss_trace({"losses": [row]}, [request])
        events = [
            (0, BORN, 5, 1, "SCV", None),
            (8, INIT, 3, 1, "Barracks", None),
            (41, DIED, 5, None, "", None),
            (50, DONE, 3, None, "", None),
            (60, BORN, 7, 1, "Marine", 3),
        ]
        self.assertEqual(milestones(events, 1, "Terran", "builder", row), (8, 50, 60))
        row["verified_tick"] = 48
        with self.assertRaisesRegex(ValueError, "receipt"):
            validate_loss_trace({"losses": [row]}, [request])
        with self.assertRaises(ValueError):
            fault("Zerg", "builder", 40)

    def test_drone_morphs_leave_the_roster_before_the_tracker_death(self):
        receipt = {
            "targets": [{"tag": i} for i in (1, 2, 3)],
            "kind": 104,
            "tick": 40,
            "verified_tick": 44,
        }
        events = [(0, BORN, i, 1, "Drone", None) for i in range(1, 6)]
        events.extend((41, DIED, i, None, "", None) for i in (1, 2, 3))
        events.extend((45, BORN, i, 1, "Drone", None) for i in (6, 7, 8))
        events.extend(
            [(48, BORN, 9, 1, "Zergling", None), (90, DIED, 5, None, "", None)]
        )
        _, third, army = milestones(events, 1, "Zerg", "workers", receipt)
        self.assertEqual((third, army), (45, 48))

        def frame(tick, tags):
            return {"tick": tick, "units": [[t, False, 104, 0, 0, 40] for t in tags]}

        samples = [frame(i, [1, 2, 3, 4]) for i in range(0, 44, 4)]
        samples += [frame(44, [4]), frame(48, [4, 6, 7, 8])]
        self.assertEqual(worker_recovery(samples, receipt, third), 48)
        samples[-1] = frame(48, [6, 7, 8])
        self.assertIsNone(worker_recovery(samples, receipt, third))
        self.assertIsNone(worker_recovery(samples, receipt, None))

    def test_tech_loss_needs_an_existing_warren_and_a_pool_dependent_birth(self):
        receipt = {"targets": [{"tag": 2}], "tick": 40, "verified_tick": 44}
        events = [
            (4, INIT, 2, 1, "SpawningPool", None),
            (12, DONE, 2, None, "", None),
            (16, INIT, 3, 1, "RoachWarren", None),
            (36, DONE, 3, None, "", None),
            (41, DIED, 2, None, "", None),
            (44, INIT, 4, 1, "SpawningPool", None),
            (48, BORN, 8, 1, "Queen", 7),
            (60, DONE, 4, None, "", None),
            (64, BORN, 9, 1, "Roach", 10),
        ]

        def score():
            return milestones(events, 1, "Zerg", "tech", receipt)

        self.assertEqual(score(), (44, 60, None))
        events.append((72, BORN, 11, 1, "Zergling", 10))
        self.assertEqual(score(), (44, 60, 72))
        events.pop(3)
        with self.assertRaisesRegex(ValueError, "Warren"):
            score()

    def test_match_the_observation_and_commands_through_the_loss(self):
        def run(tick):
            return {
                "study": {
                    "start": 4,
                    "frames": [
                        {
                            "tick": n,
                            "digest": "a",
                            "units": [],
                            "commands": [1] if n == tick else [],
                        }
                        for n in range(0, 17, 4)
                    ],
                },
                "loop_limit": 16,
                "end_tick": 16,
                "result": "Limit",
            }

        verify_prefix(run(None), run(12), 8)
        with self.assertRaisesRegex(ValueError, "divergence"):
            verify_prefix(run(None), run(8), 8)
        with self.assertRaisesRegex(ValueError, "race"):
            verify_prefix(run(None), {**run(None), "race": "Protoss"}, 8)
