import unittest
from unittest.mock import patch

from pull_defense import (
    CASES,
    DRONE,
    LIMITS,
    STARTS,
    ZERGLING,
    enemy_casualties,
    hall_outcomes,
    host_orders,
    main,
    mining_ticks,
    scenario,
    scripted_losses,
    tracker_economy,
)


class PullDefenseTests(unittest.TestCase):
    def test_early_victory_keeps_actual_mining_ticks(self):
        host = {"checkpoints": [{"tick": 4928}], "result": "Victory", "end_tick": 5260}
        self.assertEqual(mining_ticks(host), [4928])
        with self.assertRaises(ValueError):
            mining_ticks(dict(host, result="Limit"))
        with self.assertRaises(ValueError):
            mining_ticks(dict(host, end_tick=4000))

    def test_existing_front_specs(self):
        starts = {
            "torches": (
                [124.5, 159.5],
                [95.5, 157.5],
                2300,
                [-31.5, -4.5],
                [-26.3, -10.8],
            ),
            "ultra": ([42.5, 46.5], [68.5, 42.5], 2312, [29.5, -4.1], [26.0, 2.98]),
        }
        for map_name, (home, natural, pull, drone, ling) in starts.items():
            for case in (
                "mass",
                "fast",
                "late",
                "scout",
                "half",
                "slow",
                "alone",
                "push",
                "contact",
            ):
                with self.subTest(map=map_name, case=case):

                    def wave(kind, count, tick, coords):
                        return {
                            "kind": kind,
                            "count": count,
                            "tick": tick,
                            "dx": coords[0],
                            "dy": coords[1],
                            "ally": False,
                        }

                    front = [
                        wave(DRONE, {"scout": 1, "half": 6}.get(case, 12), pull, drone)
                    ]
                    if case not in ("scout", "alone"):
                        front.extend(
                            wave(
                                ZERGLING,
                                count,
                                tick + (208 if case == "slow" else 0),
                                ling,
                            )
                            for tick, count in [
                                (2544, 6),
                                (2784, 2),
                                (3024, 2),
                                (3264, 2),
                            ]
                        )
                    expected = {
                        "home": home,
                        "natural": [home[0] + 1, home[1]]
                        if case == "push"
                        else natural,
                        "focus": False,
                        "advance": True,
                        "attack_base": case not in ("push", "contact"),
                        "waves": [],
                        "front": front,
                    }
                    if expected["attack_base"]:
                        expected["breach_at"] = {"fast": 2376, "late": 2532}.get(
                            case, 2464
                        )
                    self.assertEqual(scenario(STARTS[map_name], case), expected)

    def test_controls_use_withdrawal_lings_only_and_two_drones(self):
        for start in STARTS.values():
            scout = scenario(start, "unopposed")
            self.assertTrue(scout["advance"])
            self.assertFalse(scout.get("attack_base", False))
            self.assertEqual(scout["withdraw"], list(start.guest))
            self.assertEqual(
                [(w["kind"], w["count"]) for w in scout["front"]], [(DRONE, 1)]
            )
            lings = scenario(start, "lings")
            push = scenario(start, "push")
            self.assertEqual(lings, dict(push, front=push["front"][1:]))
            pair = scenario(start, "pair")
            mass = scenario(start, "mass")
            self.assertEqual(
                pair,
                dict(mass, front=[dict(mass["front"][0], count=2), *mass["front"][1:]]),
            )

    @patch("pull_defense.run_cases")
    def test_cli_keeps_map_limit_review_and_support(self, runner):
        args = [
            "host",
            "guest",
            "out",
            "--arena-dir",
            ".",
            "--review",
            "--limit",
            "5376",
        ]
        main(["ultra", *args])
        call = runner.call_args
        self.assertEqual(call.kwargs["argv"], args)
        self.assertEqual(call.kwargs["arena"], STARTS["ultra"].arena)
        self.assertEqual(call.kwargs["limits"], LIMITS)
        self.assertEqual(call.kwargs["cases"], CASES)
        self.assertIs(call.kwargs["host_wait_for_support"], True)

    def test_tracks_worker_removals_and_credit_at_end(self):
        def event(tick, kind, **fields):
            return dict(_gameloop=tick, _event=kind, **fields)

        events = [
            event(
                0,
                "SUnitBornEvent",
                m_unitTagIndex=1,
                m_unitTagRecycle=1,
                m_controlPlayerId=1,
                m_unitTypeName=b"Drone",
            ),
            event(
                0,
                "SUnitBornEvent",
                m_unitTagIndex=2,
                m_unitTagRecycle=1,
                m_controlPlayerId=2,
                m_unitTypeName=b"Drone",
            ),
            event(
                4,
                "SUnitTypeChangeEvent",
                m_unitTagIndex=2,
                m_unitTagRecycle=1,
                m_unitTypeName=b"Extractor",
            ),
            event(
                4,
                "SUnitInitEvent",
                m_unitTagIndex=3,
                m_unitTagRecycle=1,
                m_controlPlayerId=2,
                m_unitTypeName=b"Hatchery",
            ),
            event(
                9,
                "SUnitDiedEvent",
                m_unitTagIndex=3,
                m_unitTagRecycle=1,
                m_killerPlayerId=2,
            ),
            event(
                12,
                "SUnitDiedEvent",
                m_unitTagIndex=1,
                m_unitTagRecycle=1,
                m_killerPlayerId=2,
            ),
            event(
                13,
                "SUnitBornEvent",
                m_unitTagIndex=1,
                m_unitTagRecycle=2,
                m_controlPlayerId=1,
                m_unitTypeName=b"Drone",
            ),
        ]
        workers, _, halls = tracker_economy(events, [0, 4, 12], 12)
        self.assertEqual(
            [dict(workers[t]) for t in (0, 4, 12)], [{1: 1, 2: 1}, {1: 1}, {}]
        )
        self.assertEqual(halls, {(2, 3, 4): (9, 2)})

    def test_hall_cancel_requires_accepted_local_order_and_matching_removal(self):
        samples = [
            {
                "tick": 16,
                "units": [[1, False, 86, 60.5, 50.5]],
                "commands": [
                    {
                        "code": 1,
                        "ability": 314,
                        "source": 7,
                        "target": None,
                        "tags": [1],
                    },
                    {
                        "code": 2,
                        "ability": 314,
                        "source": 7,
                        "target": None,
                        "tags": [1],
                    },
                ],
            },
        ]
        halls = {
            "buildings": [
                [0, 1, "Hatchery", 42, 46, 0, 24, 1],
                [8, 1, "Hatchery", 60, 50, None, 17, 2],
                [9, 1, "Hatchery", 58, 48, None, 17, 3],
                [10, 1, "Hatchery", 50, 48, None, 18, 4],
                [12, 2, "Hatchery", 99, 90, None, None, 5],
            ]
        }
        cancellations, orders = host_orders(samples, 12)
        self.assertEqual(cancellations, [(16, [60.5, 50.5])])
        self.assertEqual(orders["hatchery_cancel"]["tick"], 16)
        result = hall_outcomes(
            halls, {(1, 2, 8): (17, 1), (1, 3, 9): (17, 2)}, cancellations, 1
        )
        self.assertEqual(
            [r["status"] for r in result],
            [
                "completed_lost",
                "canceled",
                "destroyed_under_construction",
                "removed_unfinished_unknown",
            ],
        )

    def test_casualty_counts_exclude_structures_and_separate_overlords(self):
        game = {
            "kills": [
                [20, 1, "Drone", 0, 0, "Zergling", False],
                [20, 1, "Hatchery", 0, 0, "Zergling", True],
                [21, 2, "Zergling", 0, 0, "Drone", False],
                [22, 2, "Overlord", 0, 0, "Queen", False],
            ]
        }
        self.assertEqual(
            enemy_casualties(game, 1),
            {"workers": {"Drone": 1}, "combat": {}, "other_units": {}},
        )
        self.assertEqual(
            enemy_casualties(game, 2),
            {"workers": {}, "combat": {"Zergling": 1}, "other_units": {"Overlord": 1}},
        )

    def test_scripted_clear_excludes_original_workers_and_reused_slots(self):
        def birth(tick, slot, recycle, x=12, creator=None):
            return {
                "_event": "SUnitBornEvent",
                "_gameloop": tick,
                "m_unitTagIndex": slot,
                "m_unitTagRecycle": recycle,
                "m_controlPlayerId": 2,
                "m_unitTypeName": b"Drone",
                "m_x": x,
                "m_y": 10,
                "m_creatorUnitTagIndex": creator,
            }

        def death(tick, slot, recycle, killer=1):
            return {
                "_event": "SUnitDiedEvent",
                "_gameloop": tick,
                "m_unitTagIndex": slot,
                "m_unitTagRecycle": recycle,
                "m_killerPlayerId": killer,
            }

        spec = {
            "home": [10, 10],
            "front": [
                {"ally": False, "tick": 8, "kind": DRONE, "dx": 2, "dy": 0, "count": 2}
            ],
        }
        actor = lambda slot: (1 << 32) | (slot << 18) | 1
        raid = {
            "observed": 2,
            "observed_deaths": 2,
            "base_targets": [[12, actor(2), 999], [12, actor(3), 999]],
        }
        events = [
            birth(0, 1, 1),
            birth(10, 2, 1),
            birth(10, 3, 1),
            birth(10, 4, 1, x=19),
            birth(10, 5, 1, creator=42),
            birth(10, 6, 1),
            death(20, 1, 1),
            death(21, 2, 1),
            death(22, 3, 1),
            birth(23, 2, 2),
            death(24, 2, 2),
        ]
        result = scripted_losses(spec, raid, events, 1, 24)
        self.assertTrue(result["complete"])
        self.assertTrue(result["cleared"])
        self.assertEqual(
            result["by_kind"]["Drone"], {"spawned": 2, "dead": 2, "killed_by_host": 2}
        )
        self.assertEqual([u["died"] for u in result["waves"][0]["units"]], [21, 22])

        ambiguous = scripted_losses(spec, {**raid, "base_targets": []}, events, 1, 24)
        self.assertFalse(ambiguous["complete"])
        self.assertIsNone(ambiguous["cleared"])
        self.assertIn("cannot identify", ambiguous["issues"][0])

        missing = scripted_losses(spec, raid, events[:-3], 1, 24)
        self.assertFalse(missing["complete"])
        self.assertIsNone(missing["cleared"])
        self.assertIn(
            "scripted tracker death count differs from guest observations",
            missing["issues"],
        )


if __name__ == "__main__":
    unittest.main()
