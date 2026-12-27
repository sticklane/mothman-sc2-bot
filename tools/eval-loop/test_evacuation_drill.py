import unittest
from contextlib import redirect_stderr
from io import StringIO
from pathlib import Path
from unittest.mock import patch

from evacuation_drill import NORTH, SOUTH, line, mineral_jobs, scenario
from line_pressure import (
    EXIT_RAIDS,
    EXIT_RESCUES,
    GROUND_RAIDS,
    HOME,
    MARINE_POSTS,
    MOBILE,
    RECLAIM_CASES,
    RESCUE_CASES,
    TURN_RAIDS,
    check_rescue,
    ground_raiders,
    ground_response,
    hall_recovery,
    mobile_response,
    raid_groups,
    reclaim_response,
    reclaim_routes,
    refinery_orders,
    response_at_hall,
    return_raid,
    review,
    scv_births,
)
from line_pressure import (
    main as pressure_main,
)
from line_pressure import scenario as pressure


class EvacuationTests(unittest.TestCase):
    def test_only_completed_workers_from_the_returned_hall_count(self):
        event = {
            "_event": "Tracker.SUnitBornEvent",
            "_gameloop": 1200,
            "m_controlPlayerId": 1,
            "m_unitTypeName": b"SCV",
            "m_creatorUnitTagIndex": 20,
            "m_creatorUnitTagRecycle": 2,
        }
        events = [
            dict(event, _gameloop=800),
            event,
            dict(event, m_creatorUnitTagRecycle=1),
            dict(event, m_controlPlayerId=2),
            dict(event, m_unitTypeName=b"Marine"),
            dict(event, _gameloop=1600),
        ]
        hall = (1 << 32) | (20 << 18) | 2
        self.assertEqual(scv_births(events, 1, hall, 900, 1408), [1200])

    def test_exit_routes_change_the_attack_but_keep_the_mining_lines(self):
        pair = pressure("pair")
        for key, (wave,) in EXIT_RAIDS.items():
            trial = pressure(key)
            self.assertEqual(pair["front"][:-1], trial["front"][:-1])
            raid = trial["front"][-1]
            self.assertFalse(raid["ally"])
            self.assertEqual(
                (raid["tick"], raid["kind"], raid["count"]), (300, 55, wave[1])
            )
            self.assertEqual((raid["dx"] + HOME[0], raid["dy"] + HOME[1]), wave[2:])
        with patch("line_pressure.run_cases") as run:
            pressure_main([])
            self.assertTrue(EXIT_RAIDS.keys().isdisjoint(run.call_args.kwargs["argv"]))

    def test_mixed_ground_offsets_only_move_the_approaching_wave(self):
        side = pressure("side")
        self.assertEqual(
            set(TURN_RAIDS), {f"turn-{y}" for y in range(54, 64) if y != 59}
        )
        for key in TURN_RAIDS:
            trial = pressure(key)
            offset = int(key.split("-")[1]) - 59
            for group in trial["front"][-2:]:
                group["dy"] -= offset
            self.assertEqual(trial, side)
        with patch("line_pressure.run_cases") as run:
            pressure_main([])
            self.assertTrue(TURN_RAIDS.keys().isdisjoint(run.call_args.kwargs["argv"]))
            self.assertTrue(TURN_RAIDS.keys() <= set(run.call_args.kwargs["cases"]))

    def test_transfer_reserves_a_job_but_is_not_yet_present(self):
        host = {"end_tick": 896, "checkpoints": [{"tick": 448, "bases": []}]}
        self.assertIsNone(mineral_jobs(host))
        a = {"base": 1, "assigned": 12, "ideal": 8, "in_transit": 2}
        b = {"base": 2, "assigned": 10, "ideal": 16, "in_transit": 4}
        host["checkpoints"].append({"tick": 896, "bases": [a, b]})
        self.assertEqual(
            mineral_jobs(host),
            {
                "present_within_ideal": 14,
                "assigned_above_ideal": 4,
                "unassigned": 6,
                "in_transit": 6,
            },
        )
        for bad in (dict(b, in_transit=11), dict(b, assigned=-1), a):
            host["checkpoints"][-1]["bases"] = [a, bad]
            with self.assertRaises(ValueError):
                mineral_jobs(host)
        host["checkpoints"].append({"tick": 896, "bases": []})
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            mineral_jobs(host)

    def test_covered_gas_adds_two_hellions_at_each_site_and_needs_the_late_wave(self):
        control, covered = pressure("reaper-away"), pressure("covered-gas")
        added = covered["front"][-4:]
        self.assertEqual(covered | {"front": covered["front"][:-4]}, control)
        self.assertTrue(
            all(not u["ally"] and u["kind"] == 53 and u["tick"] == 1696 for u in added)
        )
        self.assertEqual(sum(u["dx"] < 0 for u in added), 2)
        with patch("line_pressure.run_cases") as run, redirect_stderr(StringIO()):
            with self.assertRaises(SystemExit):
                pressure_main(["host", "guest", "out", "--cases", "covered-gas"])
            run.assert_not_called()

    def test_refinery_orders_and_observed_foundations_are_distinct(self):
        gas = {"code": 1, "ability": 320, "target": 9, "tags": [2]}
        samples = [
            {"tick": 4, "commands": [gas, gas | {"code": 0}]},
            {"tick": 8, "commands": [gas | {"tags": [3]}]},
            {"tick": 12, "commands": [gas | {"target": 10}]},
        ]
        game = {"buildings": [(3, 2, "Refinery"), (22, 1, "Refinery")]}
        self.assertEqual(
            refinery_orders(samples, game, 1),
            {
                "orders": 3,
                "builders": 2,
                "geysers": 2,
                "first_order": 4,
                "first_foundation": 22,
            },
        )
        self.assertIsNone(refinery_orders([], {"buildings": []}, 1)["first_foundation"])

    def test_ground_raid_controls_keep_mining_and_routes_fixed(self):
        north, south, both, bane, mixed = (
            pressure(key)
            for key in (
                "roach-north",
                "roach-south",
                "roach-both",
                "bane-north",
                "bane-roach",
            )
        )

        def allies(spec):
            return [wave for wave in spec["front"] if wave["ally"]]

        def attackers(spec):
            return [wave for wave in spec["front"] if not wave["ally"]]

        for key in GROUND_RAIDS:
            small = pressure(key.removesuffix("-24"))
            self.assertEqual(allies(small), allies(north))
            expected = small["front"].copy()
            if key.endswith("-24"):
                index = len(allies(north)) - 1
                expected[index] = {**expected[index], "count": 24}
            self.assertEqual(pressure(key), {**small, "front": expected})
        x, y = MARINE_POSTS["north"]
        self.assertEqual(
            allies(north)[-1],
            {
                "tick": 80,
                "ally": True,
                "kind": 48,
                "count": 13,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            },
        )
        self.assertEqual(
            [wave["count"] for wave in allies(north) if wave["kind"] == 45], [16, 16]
        )
        self.assertEqual(attackers(both), attackers(north) + attackers(south))
        self.assertEqual(attackers(bane) + attackers(south), attackers(mixed))
        self.assertEqual(
            attackers(mixed),
            [{**attackers(north)[0], "kind": 9, "count": 6}, *attackers(south)],
        )
        self.assertEqual(
            [(wave["tick"], wave["kind"], wave["count"]) for wave in attackers(both)],
            [(300, 110, 3), (300, 110, 3)],
        )
        for spec in (north, south, both, bane, mixed):
            self.assertEqual(spec["natural"], [57, 53])
            self.assertEqual(spec["advance_points"], [[64, 33]])

    def test_ground_raids_are_opt_in_at_existing_limits(self):
        with patch("line_pressure.run_cases") as run:
            pressure_main([])
            self.assertTrue(
                GROUND_RAIDS.keys().isdisjoint(run.call_args.kwargs["argv"])
            )
            pressure_main(["--cases", "roach-both", "--limit", "1408"])
            self.assertEqual(
                run.call_args.kwargs["argv"],
                ["--cases", "roach-both", "--limit", "1408"],
            )
            self.assertTrue(GROUND_RAIDS.keys() <= set(run.call_args.kwargs["cases"]))

    def test_ground_raid_records_prepositioned_reserve_and_each_front(self):
        samples = [{"units": [], "commands": [], "tick": t} for t in range(0, 313, 4)]
        north_hall = [41, False, 18, *NORTH, 1500, 0, None]
        south_hall = [42, False, 18, *SOUTH, 1500, 0, None]
        squad = [
            [t, False, 48, *MARINE_POSTS["north"], 45, 0, None] for t in range(1, 14)
        ]
        sent = [1, False, 48, *SOUTH, 45, 0, None]
        north_roach = [51, True, 110, 70, 56, 145, 0, None]
        south_roach = [54, True, 110, 75, 29, 145, 0, None]
        for sample in samples[20:]:
            sample["units"] = [north_hall, south_hall]
        samples[20]["units"] += [[99, False, 48, *SOUTH, 45, 0, None]]
        for sample in samples[21:]:
            sample["units"] += squad
        samples[25]["commands"] = [
            {"code": 1, "ability": 16, "point": SOUTH, "tags": [1]}
        ]
        for sample in samples[50:]:
            sample["units"][2] = sent
        samples[76]["units"] += [[t, *south_roach[1:]] for t in (54, 55, 56)]
        samples[77]["units"] += [
            north_roach,
            [52, *north_roach[1:]],
            [53, *north_roach[1:]],
            south_roach,
        ]
        orders = [[304, tag, (57, 53)] for tag in range(51, 54)] + [
            [304, tag, (64, 33)] for tag in range(54, 57)
        ]

        result = ground_response(samples, "roach-both", orders)
        self.assertEqual(result["north"]["reserve_at_raid_spawn"], 12)
        self.assertEqual(result["north"]["first_visible_raider"], 308)
        self.assertEqual(result["north"]["first_raider_presence"], 308)
        self.assertEqual(result["south"]["reserve_at_raid_spawn"], 1)
        self.assertEqual(result["south"]["first_reserve_order"], 100)
        self.assertEqual(result["south"]["first_reserve_presence"], 200)
        self.assertEqual(result["south"]["first_raider_presence"], 304)
        self.assertEqual(result["south"]["scripted_raiders"], 3)

        orders[0][2], orders[3][2] = orders[3][2], orders[0][2]
        with self.assertRaisesRegex(ValueError, "disagrees with initial sighting"):
            ground_raiders(samples, "roach-both", orders)
        orders[0][2], orders[3][2] = orders[3][2], orders[0][2]
        with self.assertRaisesRegex(ValueError, "missing ground raid destinations"):
            ground_raiders(samples, "roach-both", orders[:-1])
        north_roach[3:5] = [47, 54]
        with self.assertRaisesRegex(ValueError, "did not appear near the north line"):
            ground_response(samples, "roach-both", orders)
        north_roach[3:5] = [70, 56]
        north_roach[2] = 9
        with self.assertRaisesRegex(ValueError, "disagrees with initial sighting"):
            ground_raiders(samples, "roach-both", orders)
        samples[21]["units"][2] = sent
        with self.assertRaisesRegex(ValueError, "displaced ground reserve"):
            ground_response(samples, "roach-both", orders)

    def test_terran_raids_keep_the_mining_setup_fixed(self):
        def lineup(key, ally):
            return [w for w in pressure(key)["front"] if w["ally"] == ally]

        self.assertEqual(lineup("air", True), lineup("two", True))
        self.assertEqual(lineup("air", False), lineup("guard", False))
        attackers = lineup("two", False)
        self.assertEqual(
            [(w["tick"], w["kind"]) for w in attackers],
            [(300, 55), (300, 105), (300, 110)],
        )
        self.assertLess(attackers[1]["dy"], attackers[0]["dy"])

    def test_pursuit_changes_only_the_raider_type(self):
        for control, case in (("solo", "pursuit"), ("pair", "pursuit-pair")):
            expected = pressure(control)
            (attacker,) = [w for w in expected["front"] if not w["ally"]]
            self.assertEqual(attacker["kind"], 55)
            attacker["kind"] = 49
            self.assertEqual(pressure(case), expected)

    def test_return_raid_varies_only_the_second_squad_and_approach(self):
        for prefix in ("reaper", "cross"):
            alone, near, away = [
                pressure(f"{prefix}-{where}") for where in ("alone", "near", "away")
            ]
            front = alone["front"]
            self.assertEqual(
                [(w["tick"], w["kind"], w["count"]) for w in front if not w["ally"]],
                [(300, 49, 2), (720, 49, 8), (720, 53, 2)],
            )
            for case in (near, away):
                squad = case["front"].pop(-3)
                self.assertEqual(case, alone)
                self.assertTrue(squad["ally"])
                self.assertEqual(
                    (squad["tick"], squad["kind"], squad["count"]), (708, 48, 6)
                )
            self.assertEqual("advance_points" in alone, prefix == "cross")

    def test_light_raids_only_vary_the_second_wave(self):
        for case, count in (("cross-four", 4), ("cross-six", 6)):
            expected = pressure("cross-alone")
            self.assertEqual(expected["front"].pop()["kind"], 53)
            expected["front"][-1]["count"] = count
            self.assertEqual(pressure(case), expected)

    def test_return_raid_splits_losses_after_the_spawn_observation(self):
        samples = [{"units": [], "commands": [], "tick": t} for t in range(0, 725, 4)]
        squad = [[t, False, 48, 60, 52, 45, 0] for t in range(1, 7)]
        samples[73]["units"] = squad
        samples[180]["units"] = squad[:-1]
        deaths = [(720, "Marine"), (721, "SCV")]
        result = return_raid(samples, "reaper-alone", deaths)
        self.assertEqual(result["first_squad_remaining"], 5)
        self.assertEqual(result["first_losses"], {"Marine": 1})
        self.assertEqual(result["later_losses"], {"SCV": 1})
        with self.assertRaisesRegex(ValueError, "missing or displaced"):
            return_raid(samples, "cross-away", deaths)

    def test_rescue_cases_only_add_the_late_squad(self):
        self.assertEqual(
            set(RESCUE_CASES),
            {
                "cross-alone-rescue",
                "cross-near-rescue",
                "reaper-alone-rescue",
                "reaper-near-rescue",
            },
        )
        self.assertEqual(set(EXIT_RESCUES.values()), set(EXIT_RAIDS))
        for key, parent in (RESCUE_CASES | EXIT_RESCUES).items():
            with self.subTest(key=key):
                spec = pressure(key)
                x, y = MARINE_POSTS["south" if key.startswith("cross") else "north"]
                self.assertEqual(
                    spec["front"].pop(),
                    {
                        "tick": 1416,
                        "ally": True,
                        "kind": 48,
                        "count": 30,
                        "dx": x - HOME[0],
                        "dy": y - HOME[1],
                    },
                )
                self.assertEqual(spec, pressure(parent))

        with patch("line_pressure.run_cases") as run, redirect_stderr(StringIO()):
            with self.assertRaises(SystemExit):
                pressure_main(["--cases", "cross-alone-rescue", "--limit", "2016"])
            run.assert_not_called()
            pressure_main(["--cases", "cross-alone-rescue", "--limit", "2464"])
            self.assertEqual(
                run.call_args.kwargs["argv"],
                [
                    "--cases",
                    "cross-alone-rescue",
                    "--limit",
                    "2464",
                ],
            )
            pressure_main([])
            self.assertTrue(
                (RESCUE_CASES | EXIT_RESCUES)
                .keys()
                .isdisjoint(run.call_args.kwargs["argv"])
            )
        with self.assertRaisesRegex(ValueError, "rescue cases require"):
            review(Path("cross-alone-rescue.json"), 2016, {})

    def test_reclaim_cases_add_the_opposite_post_and_optional_raid(self):
        self.assertEqual(
            set(RECLAIM_CASES),
            {"cross-free", "cross-busy", "reaper-free", "reaper-busy"},
        )
        for prefix, post, approach in (
            ("cross", "north", (47, 54)),
            ("reaper", "south", (75, 29)),
        ):
            baseline = pressure(f"{prefix}-alone")
            free = pressure(f"{prefix}-free")
            busy = pressure(f"{prefix}-busy")
            x, y = MARINE_POSTS[post]
            marine = {
                "tick": 1416,
                "ally": True,
                "kind": 48,
                "count": 18,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
            x, y = approach
            reaper = {
                "tick": 1416,
                "ally": False,
                "kind": 49,
                "count": 6,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
            self.assertEqual(free, {**baseline, "front": baseline["front"] + [marine]})
            self.assertEqual(
                busy,
                {
                    **free,
                    "front": free["front"] + [reaper],
                    "advance_points": [[64, 33]],
                },
            )

        with patch("line_pressure.run_cases") as run, redirect_stderr(StringIO()):
            with self.assertRaises(SystemExit):
                pressure_main(["--cases", "cross-free", "--limit", "2016"])
            run.assert_not_called()
            pressure_main(["--cases", "reaper-busy", "--limit", "2464"])
            self.assertIn("reaper-busy", run.call_args.kwargs["argv"])
            pressure_main([])
            self.assertTrue(
                RECLAIM_CASES.keys().isdisjoint(run.call_args.kwargs["argv"])
            )
        with self.assertRaisesRegex(ValueError, "rescue cases require"):
            review(Path("reaper-busy.json"), 2016, {})

    def test_reclaim_response_tracks_the_late_squad_and_both_raid_groups(self):
        samples = [{"units": [], "commands": [], "tick": t} for t in range(0, 1433, 4)]
        squad = [[tag, False, 48, 60, 52, 45, 0] for tag in range(1, 19)]
        north_raider = [38, True, 49, *NORTH, 60, 0]
        south_raider = [24, True, 49, *SOUTH, 60, 0]
        move = {"code": 1, "ability": 23, "tags": [1], "point": SOUTH}
        samples[355]["units"] = squad
        samples[355]["commands"] = [{**move, "tags": [90]}, {**move, "code": 2}]
        samples[356]["units"] = [squad[0], north_raider, south_raider]
        samples[356]["commands"] = [move]
        samples[357]["units"] = [
            [1, False, 48, *SOUTH, 45, 8],
            north_raider,
            south_raider,
        ]
        orders = (
            [[304, tag, (57, 53)] for tag in range(20, 22)]
            + [[724, tag, (64, 33)] for tag in range(23, 33)]
            + [[1420, tag, (57, 53)] for tag in range(34, 40)]
        )
        result = reclaim_response(samples, "cross-busy", orders)
        self.assertEqual(result["spawn_post"], "north")
        self.assertEqual(
            result["first_move"], {"tick": 1424, "point": SOUTH, "marines": 1}
        )
        self.assertEqual(result["south"]["first_reserve_order"], 1424)
        self.assertEqual(result["south"]["first_reserve_contact"], 1428)
        self.assertIsNone(result["north"]["first_reserve_contact"])
        self.assertEqual(
            result["routes"],
            {
                "point_attack_commands": 1,
                "marines_by_destination": {"north": 0, "south": 1, "outside": 0},
                "premature_switches": 0,
            },
        )

        orders[-1][2] = (64, 33)
        with self.assertRaisesRegex(ValueError, "unexpected reclaim raid destination"):
            reclaim_response(samples, "cross-busy", orders)
        orders[-1][2] = (57, 53)
        samples[355]["units"] = squad[:-1]
        with self.assertRaisesRegex(ValueError, "missing or displaced rescue"):
            reclaim_response(samples, "cross-busy", orders)
        samples[355]["units"] = [*squad[:-1], [18, False, 48, 60, 34, 45, 0]]
        with self.assertRaisesRegex(ValueError, "missing or displaced rescue"):
            reclaim_response(samples, "cross-busy", orders)

    def test_reclaim_routes_counts_only_point_attack_reassignments_before_arrival(self):
        outside = (90, 80)
        mid = (60, 43)

        def order(tags, point, **changes):
            return {"code": 1, "ability": 23, "tags": tags, "point": point, **changes}

        def sample(first, second, *commands):
            return {
                "units": [[1, False, 48, *first, 45], [2, False, 48, *second, 45]],
                "commands": commands,
            }

        samples = [
            sample(NORTH, NORTH, order([1, 2, 90], SOUTH)),
            sample(
                mid,
                SOUTH,
                order([1], SOUTH, ability=3674),
                order([1], NORTH, ability=16),
                order([1], None, target=99),
                order([1], NORTH, code=2),
                order([1], NORTH, queue=True),
            ),
            # The second Marine already reached south, then moved out of it.
            sample(mid, mid, order([1, 2], NORTH)),
            sample(NORTH, NORTH, order([1], outside)),
            sample(mid, NORTH, order([1], SOUTH)),
        ]
        self.assertEqual(
            reclaim_routes(samples, {1, 2}),
            {
                "point_attack_commands": 5,
                "marines_by_destination": {"north": 2, "south": 2, "outside": 1},
                "premature_switches": 2,
            },
        )

    def test_rescue_requires_all_thirty_new_marines_at_the_intended_post(self):
        samples = [{} for _ in range(356)]
        squad = [[tag, False, 48, 60, 34, 45] for tag in range(1, 31)]
        samples[354] = {"units": []}
        samples[355] = {"units": squad}
        check_rescue(samples, "south")
        with self.assertRaisesRegex(ValueError, "missing or displaced rescue"):
            check_rescue(samples, "north")
        samples[354]["units"] = [squad[-1]]
        with self.assertRaisesRegex(ValueError, "missing or displaced rescue"):
            check_rescue(samples, "south")
        samples[354]["units"] = []
        squad[-1] = squad[-2]
        with self.assertRaisesRegex(ValueError, "missing or displaced rescue"):
            check_rescue(samples, "south")

    def test_hall_recovery_follows_the_original_tag_through_flight(self):
        tag = (1 << 32) | (2 << 18) | 1
        old = [tag, False, 18, *SOUTH, 1000, 0, None]
        flying = [tag, False, 36, *SOUTH, 800, 0, None]
        landed = [tag, False, 18, 66, 34, 800, 0, None]
        other = [tag + 1, False, 18, *SOUTH, 1500, 0, None]
        train = {"tags": [tag], "ability": 524, "code": 1}
        samples = [{"tick": t, "units": [], "commands": []} for t in range(0, 33, 4)]
        for n, units in enumerate(
            ([old], [flying], [flying], [landed], [landed], [landed]), 3
        ):
            samples[n]["units"] = units
        samples[4]["commands"] = [train]
        samples[6]["commands"] = [{**train, "code": 2}, {**train, "tags": [tag + 1]}]
        samples[7]["commands"] = [train]
        game = {"buildings": [[8, 1, "CommandCenter", 65, 30, 9, None, 2]]}
        checkpoint = {"tick": 32, "bases": [{"base": tag, "assigned": 9}]}
        host = {"player_id": 1, "checkpoints": [checkpoint]}
        row = hall_recovery(samples, SOUTH, host, game)
        self.assertEqual(
            row,
            {
                "tag": tag,
                "flights": [
                    {
                        "takeoff": 16,
                        "landing": 24,
                        "landing_xy": [66, 34],
                        "first_scv_order": 28,
                    }
                ],
                "death": None,
                "state_at_cutoff": "grounded",
                "assigned_at_cutoff": 9,
                "operating_at_cutoff": True,
            },
        )
        checkpoint["bases"][0]["assigned"] = 0
        self.assertFalse(
            hall_recovery(samples, SOUTH, host, game)["operating_at_cutoff"]
        )
        host["checkpoints"] = []
        with self.assertRaisesRegex(ValueError, "missing or ambiguous cutoff"):
            hall_recovery(samples, SOUTH, host, game)
        row = hall_recovery(samples, SOUTH, host, game, allow_missing_checkpoint=True)
        self.assertEqual(row["state_at_cutoff"], "grounded")
        self.assertIsNone(row["assigned_at_cutoff"])
        self.assertIsNone(row["operating_at_cutoff"])
        host["checkpoints"] = [checkpoint]

        samples[-1]["units"] = [flying]
        checkpoint["bases"] = []
        row = hall_recovery(samples, SOUTH, host, game)
        self.assertEqual(row["state_at_cutoff"], "airborne")
        self.assertIsNone(row["flights"][-1]["landing"])
        self.assertFalse(row["operating_at_cutoff"])

        samples[-1]["units"] = [other]
        checkpoint["bases"] = [{"base": tag + 1, "assigned": 16}]
        with self.assertRaisesRegex(ValueError, "tracker death disagrees"):
            hall_recovery(samples, SOUTH, host, game)
        game["buildings"][0][6] = 31
        row = hall_recovery(samples, SOUTH, host, game)
        self.assertEqual(row["state_at_cutoff"], "dead")
        self.assertEqual(row["assigned_at_cutoff"], 0)
        self.assertFalse(row["operating_at_cutoff"])

        samples[3]["units"].append(other)
        with self.assertRaisesRegex(ValueError, "one original Command Center"):
            hall_recovery(samples, SOUTH, host, game)

    def test_mobile_reserve_matches_single_and_simultaneous_raids(self):
        north, south, both, large = (pressure(case) for case in MOBILE)
        self.assertEqual(both["natural"], north["natural"])
        self.assertEqual(both["advance_points"], [south["natural"]])
        allies = [w for w in both["front"] if w["ally"]]
        self.assertEqual(allies, north["front"][:-1])
        self.assertEqual(allies, south["front"][:-1])
        self.assertEqual(both["front"][-2:], north["front"][-1:] + south["front"][-1:])
        self.assertEqual(
            [(w["tick"], w["kind"], w["count"]) for w in allies[-2:]],
            [(288, 48, 6), (288, 48, 6)],
        )
        self.assertEqual(
            large["front"],
            allies[:-2]
            + [{**wave, "count": 12} for wave in allies[-2:]]
            + both["front"][-2:],
        )
        samples = [{} for _ in range(77)]
        samples[76]["units"] = [
            [1, True, 55, 49, 56],
            [4, True, 55, 68, 21],
        ]
        orders = [
            [304, tag, point]
            for tags, point in (
                ((1, 2, 3), north["natural"]),
                ((4, 5, 6), south["natural"]),
            )
            for tag in tags
        ]
        self.assertEqual(
            raid_groups(samples, MOBILE["mobile-both"], orders),
            {"north": {1, 2, 3}, "south": {4, 5, 6}},
        )
        orders[0][2], orders[3][2] = orders[3][2], orders[0][2]
        with self.assertRaisesRegex(ValueError, "unexpected mobile raid destination"):
            raid_groups(samples, MOBILE["mobile-both"], orders)

    def test_reject_an_entire_squad_placed_across_the_cliff(self):
        samples = [{"units": []} for _ in range(77)]
        samples[73]["units"] = [
            [tag, False, 48, *((58, 42) if tag < 6 else (82, 39)), 45, 0, None]
            for tag in range(12)
        ]
        with self.assertRaisesRegex(ValueError, "displaced mobile reserve"):
            mobile_response(samples, "mobile-north", [])

    def test_mobile_and_ground_reviews_accept_and_report_early_endpoints(self):
        host = {
            "player_id": 1,
            "score": {"collected_minerals": 0},
            "stats": {"charged_events": 0},
            "result": "Victory",
            "end_tick": 1672,
        }
        game = {
            "kills": [],
            "buildings": [
                (0, 1, "CommandCenter", 1, 2, 0, 1200),
                (12, 1, "CommandCenter", 3, 4, None, 1200),
                (12, 2, "CommandCenter", 3, 4, 16, 1200),
            ],
        }
        with (
            patch(
                "line_pressure.checked_front",
                return_value=(host, game, [], {}),
            ) as checked,
            patch("line_pressure.line"),
            patch("line_pressure.mobile_response"),
            patch("line_pressure.ground_response"),
            patch("line_pressure.hall_recovery"),
        ):
            row = review(Path("mobile-both-24.json"), 2016, {})
            self.assertEqual(row["completed_halls_lost"], 1)
            self.assertFalse(row["losses"])
            self.assertTrue(checked.call_args.kwargs["allow_terminal"])
            self.assertEqual(
                (row["result"], row["end_tick"], row["limit"]), ("Victory", 1672, 2016)
            )
            ground = review(Path("roach-both.json"), 2016, {})
            self.assertEqual(ground["end_tick"], 1672)
            self.assertTrue(checked.call_args.kwargs["allow_terminal"])
            self.assertEqual(set(ground["hall_recovery"]), {"north", "south"})
            legacy = review(Path("both.json"), 2016, {})
            self.assertFalse(checked.call_args.kwargs["allow_terminal"])
            self.assertNotIn("end_tick", legacy)

    def test_mobile_orders_presence_and_local_firing_are_separate(self):
        def sample(tick, *units, commands=()):
            return {"tick": tick, "units": units, "commands": commands}

        def marine(tag, position, cooldown=0):
            return [tag, False, 48, *position, 45, cooldown, None]

        hall = [41, False, 18, *NORTH, 1500, 0, None]
        raider = [50, True, 55, *NORTH, 140, 0, None]
        other = [51, True, 55, *NORTH, 140, 0, None]
        reserve = marine(1, SOUTH)
        order = {"code": 1, "ability": 16, "point": NORTH, "target": None, "tags": [1]}
        frames = [
            sample(300, hall, reserve, commands=[{**order, "code": 3}]),
            sample(304, hall, reserve, commands=[order]),
            sample(308, hall, marine(1, NORTH), other),
            sample(312, hall, marine(1, NORTH, 4), other),
            sample(316, hall, marine(1, NORTH, 8), raider, marine(2, NORTH, 8)),
            sample(320, marine(2, NORTH, 4), marine(3, NORTH), raider),
        ]
        result = response_at_hall(frames, NORTH, {1, 2}, {50})
        self.assertEqual(result["first_reserve_order"], 304)
        self.assertEqual(result["first_reserve_presence"], 308)
        self.assertEqual(result["first_raider_presence"], 316)
        self.assertEqual(result["first_reserve_contact"], 316)
        self.assertEqual(result["first_hall_missing"], 320)
        self.assertEqual(result["reserve_visitors"], 2)
        self.assertEqual(result["reserve_visitor_survivors"], 1)
        self.assertEqual(result["reserve_contact_survivors"], 0)
        cliff = (NORTH[0] - 14, NORTH[1])
        exposed = [50, True, 55, NORTH[0] - 9, NORTH[1], 140, 0, None]
        distant = response_at_hall(
            [
                sample(300, hall, marine(1, cliff), exposed),
                sample(304, hall, marine(1, cliff, 8), exposed),
            ],
            NORTH,
            {1},
            {50},
        )
        self.assertIsNone(distant["first_reserve_presence"])
        self.assertEqual(distant["first_reserve_contact"], 304)
        self.assertEqual(distant["reserve_in_contact"], 1)
        frames[1]["commands"] = [{"code": 1, "ability": 23, "target": 50, "tags": [1]}]
        self.assertEqual(
            response_at_hall(frames, NORTH, {1, 2}, {50})["first_reserve_order"], 304
        )

    def test_terran_returns_follow_original_scvs_only(self):
        def sample(*units):
            return {"tick": 300, "units": units, "commands": []}

        original = [[tag, False, 45, *NORTH, 45, 0, 41] for tag in range(1, 17)]
        samples = [sample() for _ in range(76)]
        samples[4] = samples[75] = sample(
            [41, False, 18, *NORTH, 1500, 0, None], *original
        )
        samples.append(
            sample(
                [42, False, 18, *SOUTH, 1500, 0, None],
                [1, False, 45, *SOUTH, 45, 0, 42],
                [17, False, 45, *SOUTH, 45, 0, 42],
                *original[2:],
            )
        )
        result = line(samples, NORTH, worker=45, hall=18)
        self.assertEqual(result["original_survivors"], 15)
        self.assertEqual(result["alive_with_other_return"], 1)
        with self.assertRaisesRegex(ValueError, "working miners"):
            line(samples, NORTH)

    def test_receiving_hall_losses_follow_original_workers_across_samples(self):
        def worker(tag, point, target=None):
            return [tag, False, 45, *point, 45, 0, target]

        def hall(tag, kind, point):
            return [tag, False, kind, *point, 1500, 0, None]

        def sample(tick, *units):
            return {"tick": tick, "units": units, "commands": []}

        west = (30.5, 61.5)
        original = [worker(tag, NORTH, 41) for tag in range(1, 17)]
        samples = [sample(tick) for tick in range(0, 304, 4)]
        samples[4] = sample(16, hall(41, 18, NORTH), hall(42, 18, SOUTH), *original)
        samples[75] = sample(300, hall(41, 18, NORTH), hall(42, 18, SOUTH), *original)
        samples.extend(
            [
                sample(
                    304,
                    hall(41, 18, west),
                    hall(42, 132, SOUTH),
                    hall(43, 18, west),
                    worker(1, SOUTH),
                    worker(2, SOUTH, 42),
                    worker(3, west, 41),
                    worker(4, SOUTH, 42),
                    worker(5, west, 43),
                    worker(17, SOUTH, 42),
                    *original[6:],
                ),
                sample(
                    308,
                    hall(42, 134, SOUTH),
                    worker(2, SOUTH, 42),
                    worker(4, NORTH),
                    worker(6, SOUTH, 42),
                    *original[6:],
                ),
                sample(312, worker(4, NORTH), *original[6:]),
            ]
        )

        result = line(samples, NORTH, worker=45, hall=18)
        self.assertEqual(result["original_survivors"], 11)
        self.assertEqual(result["ever_near_receiving_hall"], 3)
        self.assertEqual(result["lost_after_near_receiving_hall"], 2)
        self.assertEqual(result["lost_without_near_receiving_hall"], 3)
        self.assertEqual(result["lost_after_targeting_nearby_receiving_hall"], 1)

    def test_heavy_attack_controls_change_only_support_or_attackers(self):
        def group(key, ally):
            return [w for w in scenario(key)["front"] if w["ally"] == ally]

        heavy = group("mixed", False)
        self.assertEqual([w["kind"] for w in heavy], [109, 109, 109, 109, 107])
        self.assertEqual(group("melee", False), heavy[:-1])
        self.assertEqual(group("screened", False), heavy)
        guards = group("screened", True)
        self.assertEqual(guards[:-1], group("mixed", True))
        self.assertEqual((guards[-1]["kind"], guards[-1]["count"]), (83, 6))
        self.assertEqual([w["kind"] for w in group("single", False)], [105])
        self.assertEqual([w["kind"] for w in group("pair", False)], [105, 105])
        for actor, moved in zip(heavy, group("approach", False), strict=True):
            self.assertEqual(moved["kind"], actor["kind"])
            self.assertAlmostEqual(moved["dx"], actor["dx"] - 4)
            self.assertAlmostEqual(moved["dy"], actor["dy"] + 4)
        for key in ("mixed", "melee", "screened", "single", "pair", "approach"):
            self.assertEqual(scenario(key)["natural"], scenario("south")["natural"])

    def test_parallel_raid_adds_both_groups_after_initial_mining(self):
        spec = scenario("double")
        attackers = [w for w in spec["front"] if not w["ally"]]
        self.assertTrue(all(w["tick"] == 300 for w in attackers))
        self.assertEqual(
            [sum(w["count"] for w in attackers if w["kind"] == k) for k in (48, 51)],
            [20, 10],
        )
        self.assertEqual(sum(w["count"] for w in spec["front"] if w["kind"] == 84), 32)

    def test_return_trips_and_losses_follow_original_tags(self):
        def sample(*units, commands=()):
            return {"tick": 300, "units": units, "commands": commands}

        def worker(tag, base, target):
            return [tag, False, 84, *base, 40, 0, target]

        def order(source):
            return {"tags": [1, 2], "code": 1, "ability": 3666, "source": source}

        a = [41, False, 59, *NORTH, 100, 0, None]
        b = [42, False, 59, *SOUTH, 100, 0, None]
        original = [worker(i, NORTH, 41) for i in range(1, 17)]
        samples = [sample() for _ in range(76)]
        samples[4] = samples[75] = sample(a, b, *original)
        samples.append(
            sample(
                b,
                worker(1, SOUTH, 42),
                worker(2, SOUTH, 42),
                commands=[
                    {**order(7), "ability": 23, "code": 113},
                    {**order(7), "ability": 23, "tags": [1, 17]},
                    order(7),
                ],
            )
        )
        samples.append(
            sample(
                b,
                worker(1, NORTH, None),
                worker(17, NORTH, None),
                *original[2:],
                commands=[order(2**32 - 2)],
            )
        )
        result = line(samples, NORTH)
        self.assertFalse(result["hall_survived"])
        self.assertEqual(result["ordered_to_attack"], 1)
        self.assertEqual(result["first_attack_order"], 300)
        self.assertEqual(result["first_defensive_gather"], 300)
        self.assertEqual(result["original_survivors"], 15)
        self.assertEqual(result["lost_after_defensive_gather"], 1)
        self.assertEqual(result["lost_without_defensive_gather"], 0)
        self.assertEqual(result["reassigned_after_escape"], 2)
        self.assertEqual(result["alive_with_other_return"], 1)
        self.assertEqual(result["reentered"], 1)
        self.assertEqual(result["recall_arrivals"], 0)
        samples[76]["tick"] = 384
        samples[77]["tick"] = 388
        samples[75]["tick"] = 380
        cast = {"tags": [42], "code": 3, "ability": 3757}
        samples[75]["commands"] = [cast]
        self.assertEqual(line(samples, NORTH)["recall_arrivals"], 0)
        cast["code"] = 1
        cast["tags"] = [41]
        self.assertEqual(line(samples, NORTH)["recall_arrivals"], 0)
        cast["tags"] = [42]
        samples[75]["tick"] = 300
        samples[76:76] = [
            dict(sample(a, b, *original), tick=t) for t in range(304, 384, 4)
        ]
        result = line(samples, NORTH)
        self.assertEqual(result["recall_arrivals"], 2)
        self.assertEqual(result["first_recall_arrival"], 384)
        self.assertEqual(result["recall_survivors"], 1)
        samples[3] = sample(original[0])
        with self.assertRaisesRegex(ValueError, "working miners"):
            line(samples, NORTH)
        samples[3] = sample()
        original[0][7] = None
        with self.assertRaisesRegex(ValueError, "working miners"):
            line(samples, NORTH)
