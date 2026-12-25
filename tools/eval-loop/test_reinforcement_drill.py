import unittest

from reinforcement_drill import (
    CASES,
    TYPES,
    cancelled_halls,
    casualties,
    check_spawns,
    first_contact,
    limits,
    march_restarts,
    raid_sites,
    scenario,
    settings,
    tank_report,
)


class ReinforcementTest(unittest.TestCase):
    def test_all_fronts_have_distinct_live_schedules(self):
        for front, cases in CASES.items():
            schedules = set()
            for name in cases:
                waves = scenario(front, name)["front"]
                self.assertTrue(
                    all(
                        w["tick"] % 4 == 0 and w["tick"] < min(limits(front))
                        for w in waves
                    )
                )
                schedules.add(
                    tuple(
                        (w["tick"], w["kind"], w["count"], w["dx"], w["dy"])
                        for w in waves
                    )
                )
            self.assertEqual(len(schedules), len(cases))

    def test_magannatha_controls_isolate_screen_and_tank_timing(self):
        def layout(case):
            spec = scenario("magannatha", case)
            x, y = spec["home"]
            return [
                (w["tick"], TYPES[w["kind"]], x + w["dx"], y + w["dy"])
                for w in spec["front"]
                for _ in range(w["count"])
            ]

        screen = layout("screen")
        self.assertIn((3600, "BarracksReactor", 131, 38), screen)
        self.assertEqual(len(screen), 6)
        gun = (4900, "SiegeTankSieged", 133.5, 36.125)
        self.assertEqual(layout("single"), screen + [gun])
        self.assertEqual(layout("late"), screen + [(5864, *gun[1:])])
        self.assertEqual(layout("open"), [(3600, "Bunker", 112.5, 32.5), gun])
        pair = layout("pair")
        self.assertEqual(pair[:-1], layout("single"))
        self.assertEqual(layout("forward")[:-3], pair)
        self.assertTrue(all(w[1] == "SiegeTankSieged" for w in layout("forward")[6:]))

    def test_first_contact_tracks_first_gun_and_accepted_replacements(self):
        def scene(tick, hp, *orders):
            units = [
                [1, False, 48, 0, 0, 45],
                [2, True, 21, 1, 0, 1000],
                [3, True, 32, 2, 0, hp],
                [4, True, 32, 3, 0, 15],
            ]
            return {"tick": tick, "units": units, "commands": list(orders)}

        gun = {"code": 1, "ability": 23, "tags": [1], "target": 3}
        structure = gun | {"target": 2}
        frames = [
            {"tick": 0, "commands": []},
            scene(4, 175, gun),
            scene(8, 160, structure | {"code": 2}, structure | {"queue": True}),
            scene(12, 165, structure),
            scene(16, 100, gun),
            scene(20, 110, {"code": 1, "ability": 16, "tags": [1]}),
            scene(24, 110, structure),
            scene(28, 50, gun),
        ]
        losses = [{"tick": t, "killer": "SiegeTankSieged"} for t in (4, 12, 28)]
        report = first_contact(frames, losses, window=20)
        self.assertEqual(report["lowest_reported_health"], 100)
        self.assertEqual(report["retargets"], [[1, 4, 12, 21]])
        self.assertEqual(report["unit_orders"], {"SiegeTankSieged": 2, "Barracks": 2})
        self.assertEqual(report["army_deaths_to_tanks"], 1)
        self.assertIsNone(first_contact(frames[:1], losses))

    def test_resume_tracks_individual_orders_and_excludes_redirection(self):
        def frame(tick, tags, ability, **fields):
            order = {"tags": tags, "ability": ability, "source": 2, "code": 1} | fields
            return {"tick": tick, "commands": [order]}

        frames = [
            frame(20, [1, 2, 3, 4, 5], 23, point=[5, 7]),
            frame(28, [1, 2, 3, 4, 5], 4),
            frame(32, [3], 16, source=9),
            frame(32, [1], 16, code=2),
            frame(36, [1, 3], 23, point=[5, 7]),
            frame(36, [2], 23, point=[5, 8]),
            frame(36, [4], 23, point=[5, 7], queue=True),
            frame(48, [5], 3674, point=[5, 7]),
        ]
        self.assertEqual(
            list(march_restarts(frames)), [[1, 20, 28, 36], [5, 20, 28, 48]]
        )

    def test_reserve_keeps_the_same_front_while_both_expansions_are_hit(self):
        deep = scenario("tvt", "deep")["front"]
        for case, count in [("split", 5), ("mass", 8)]:
            spec = scenario("reserve", case)
            self.assertEqual(spec["front"][:-2], deep)
            a, b = spec["front"][-2:]
            self.assertEqual(a["tick"], b["tick"])
            self.assertNotEqual(a["dy"], b["dy"])
            self.assertEqual((a["count"], b["count"]), (count, count))
        quiet = scenario("ley", "quiet")["front"]
        full = scenario("ley", "full")["front"]
        self.assertEqual(quiet, full[:-2])
        self.assertEqual([w["count"] for w in full[-2:]], [22, 10])

    def test_raid_separates_a_missing_target_from_an_actual_defense(self):
        natural = [1, False, 18, 115.5, 141.5, 1500]
        other = [2, False, 18, 84.5, 145.5, 1500]
        frame = {"units": [natural, other]}
        frames = [frame] * (10400 // 4 + 1)
        frames.append({"units": [[1, False, 132, 115.5, 141.5, 1500]]})
        a, b = raid_sites("reserve", "split", frames)
        self.assertTrue(a["same_hall_at_end"])
        self.assertFalse(b["present"])
        self.assertIsNone(b["same_hall_at_end"])
        frames[-1] = {"units": [[3, *natural[1:]]]}
        self.assertFalse(
            next(raid_sites("reserve", "split", frames))["same_hall_at_end"]
        )
        self.assertEqual(list(raid_sites("ley", "quiet", frames)), [])

    def test_raid_response_requires_visible_contact_and_distinguishes_late_help(self):
        hall = [1, False, 18, 72.5, 85.5, 650]
        worker = [2, False, 45, 72, 88, 45]
        raider = [3, True, 110, 73, 86, 145]
        marine = [4, False, 48, 70, 86, 45]
        distant = [5, False, 48, 47, 72, 45]
        frames = [{}] * (8860 // 4)
        self.assertEqual(list(raid_sites("ley", "light", frames)), [])
        frames += [
            {"units": [hall, worker, raider, distant], "enemy_cells": [[3, 1]]},
            {"units": [hall, raider], "enemy_cells": [[3, 2]]},
            {"units": [marine]},
        ]
        row = next(raid_sites("ley", "light", frames))
        self.assertEqual(row["defenders_at_wave"], 0)
        self.assertEqual(row["contact_tick"], 8864)
        self.assertEqual(row["first_defender_tick"], 8868)
        self.assertEqual((row["workers_at_wave"], row["workers_at_end"]), (1, 0))
        self.assertFalse(row["same_hall_at_end"])
        frames[-2]["units"].append(marine)
        self.assertEqual(
            next(raid_sites("ley", "light", frames))["first_defender_tick"], 8864
        )

    def test_cancel_needs_an_accepted_order_and_the_same_hall_to_disappear(self):
        base = [1, False, 18, 72.5, 85.5, 81]
        cmd = {"tags": [1], "ability": 314, "code": 1}
        frame = {"tick": 8916, "units": [base], "bank": 40, "commands": [cmd]}
        after = {"tick": 8920, "units": [], "bank": 345, "commands": []}
        found = list(cancelled_halls([frame, after]))
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]["mineral_change"], 305)
        del frame["bank"]
        self.assertIsNone(next(cancelled_halls([frame, after]))["mineral_change"])
        for changed in [{"code": 44}, {"tags": [3]}, {"ability": 23}]:
            self.assertFalse(
                list(cancelled_halls([frame | {"commands": [cmd | changed]}, after]))
            )
        self.assertFalse(list(cancelled_halls([frame, after | {"units": [base]}])))

    def test_tank_waves_and_races(self):
        for front, race in (("zvt", "Zerg"), ("tvt", "Terran")):
            self.assertEqual(settings(front)["race"], race)
            for key, count in (
                ("open", 0),
                ("single", 1),
                ("screen", 1),
                ("nest", 3),
                ("deep", 4),
            ):
                waves = scenario(front, key)["front"]
                self.assertEqual(waves, sorted(waves, key=lambda w: w["tick"]))
                self.assertEqual(
                    sum(w["count"] for w in waves if w["kind"] == 32), count
                )

    def test_tank_fire_preserves_local_support_and_actual_cells(self):
        game = {
            "born": [
                (12, 1, "SiegeTankSieged", 1, 1),
                (16, 2, "SiegeTankSieged", 2, 3),
            ],
            "kills": [
                (24, 1, "Roach", 10, 10, "SiegeTankSieged"),
                (25, 1, "Zergling", 10, 10, "Marine"),
            ],
        }
        units = [
            [1, False, 110, 10, 10, 5],
            [2, False, 105, 10, 11, 35],
            [3, False, 105, 20, 10, 35],
            [4, True, 48, 11, 10, 45],
        ]
        losses = list(casualties(game, 1, [{"omissions": [], "units": units}] * 7))
        self.assertEqual(len(losses), 2)
        self.assertEqual(
            tank_report(game, 1, losses),
            {"placements": [[16, 2, 3]], "losses_by_group_size": {2: 1}},
        )

    def test_separate_hall_and_ignore_starting_base(self):
        spec = scenario("creep", "open")
        game = {
            "buildings": [(0, 2, "Hatchery"), (3402, 2, "Hatchery")],
            "born": [(4402, 2, "Queen"), (4402, 1, "Marine")],
        }
        self.assertEqual(check_spawns(spec, game, 1, {}), 0)
        game["buildings"].pop()
        with self.assertRaisesRegex(ValueError, "missing"):
            check_spawns(spec, game, 1, {})

    def test_battery_must_be_powered_and_on_time(self):
        spec = scenario("battery", "thin")
        game = {
            "buildings": [],
            "born": [(w["tick"] + 2, 2, TYPES[w["kind"]]) for w in spec["front"]],
        }
        battery = {"powered_frames": 0, "energy_spent": 55}
        evidence = {"batteries": {"a": battery}}
        with self.assertRaisesRegex(ValueError, "powered"):
            check_spawns(spec, game, 1, evidence)
        battery["powered_frames"] = 1
        self.assertEqual(check_spawns(spec, game, 1, evidence), 55)
        game["born"][1] = (4045, 2, "ShieldBattery")
        with self.assertRaisesRegex(ValueError, "mistimed"):
            check_spawns(spec, game, 1, evidence)

    def test_pre_loss_count_is_local_and_uses_previous_observation(self):
        game = {
            "kills": [
                (8, 1, "Reaper", 10, 10, "Stalker"),
                (9, 2, "Marine", 10, 10, "Reaper"),
            ]
        }
        frame = {
            "omissions": [],
            "units": [
                [1, False, 49, 10, 10, 1],
                [2, False, 48, 18, 10, 45],
                [3, False, 48, 19, 10, 45],
                [4, True, 48, 11, 10, 45],
                [5, False, 45, 11, 10, 45],
            ],
        }
        rows = list(casualties(game, 1, [None, frame, None]))
        self.assertEqual([(r["nearby"], r["total"]) for r in rows], [(2, 3)])
        frame["omissions"] = [{"tag": 1, "reason": "Budget"}]
        self.assertEqual(list(casualties(game, 1, [None, frame, None])), rows)
        frame["units"] = None
        with self.assertRaisesRegex(ValueError, "incomplete"):
            list(casualties(game, 1, [None, frame, None]))

    def test_both_tank_modes_count_toward_local_support(self):
        game = {
            "kills": [
                (8, 1, "SiegeTank", 10, 10, "Marine"),
                (8, 1, "SiegeTankSieged", 10, 10, "Marine"),
            ]
        }
        frame = {"units": [[1, False, 32, 10, 11, 90], [2, False, 33, 10, 10, 5]]}
        self.assertEqual(
            [r["nearby"] for r in casualties(game, 1, [None, frame])], [2, 2]
        )
