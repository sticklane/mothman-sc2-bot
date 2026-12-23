import unittest

from reload_drill import (
    by_location,
    cycles,
    defense,
    exchanges,
    first_front_exchange,
    host_race,
    raid_window,
    scenario,
    worker_contact,
    worker_reloads,
)


def command(ability, *tags, code=1, source=2):
    return {"ability": ability, "tags": tags, "code": code, "source": source}


def sample(tick, cooldown, *commands):
    return {
        "tick": tick,
        "units": [
            [1, False, 48, 3, 4, 45, cooldown],
            [2, True, 48, 5, 6, 45, cooldown],
            [3, False, 45, 7, 8, 45, cooldown],
            [4, False, 48, 9, 10, 45, cooldown],
        ],
        "commands": commands,
    }


class ReloadDrillTest(unittest.TestCase):
    def test_supply_drills_change_only_one_gap_or_add_an_attack(self):
        for name, race in (("depot", "Terran"), ("pylon", "Protoss")):
            for side in ("nw", "se"):
                closed, opened, raid = [
                    scenario(f"{name}{case}-{side}")
                    for case in ("closed", "open", "raid")
                ]
                self.assertEqual(host_race(f"{name}closed-{side}", closed), race)
                self.assertEqual(closed["front"][:-1], opened["front"][:-1])
                self.assertEqual(
                    abs(closed["front"][-1]["dx"] - opened["front"][-1]["dx"]), 1
                )
                self.assertEqual(closed["front"], raid["front"][:-1])
                self.assertTrue(all(w["ally"] for w in closed["front"]))
                self.assertFalse(raid["front"][-1]["ally"])
                self.assertEqual(raid["front"][-1]["tick"], 392)

    def test_exchanges_use_the_preceding_frame_and_local_orders(self):
        spec = scenario("roadraid-nw")
        units = [
            [1, False, 48, 82, 87, 5, 8, 4],
            [2, False, 45, *spec["home"], 45, 0, 4],
            [3, True, 73, *spec["home"], 90, 0, None],
            [4, True, 73, 82, 87, 12, 0, None],
        ]
        samples = [{"tick": 116, "units": units}, {"tick": 120, "units": []}]
        kills = [
            (120, 2, "Marine", 82, 87, "Zealot", False),
            (119, 1, "Zealot", *spec["home"], "SCV", False),
        ]
        home, front = exchanges(samples, kills, spec, 2)
        self.assertEqual((home["location"], home["lost_by"]), ("home", "enemy"))
        self.assertEqual(home["observation"]["enemies"][0]["friendly_orders"], 0)
        self.assertEqual((front["location"], front["lost_by"]), ("front", "own"))
        self.assertEqual(front["observation"]["tick"], 116)
        self.assertEqual(
            front["observation"]["enemies"],
            [{"tag": 4, "kind": 73, "hp_and_shields": 12, "friendly_orders": 1}],
        )

    def test_missing_frames_orders_and_lost_vision_stay_distinct(self):
        spec = scenario("home-nw")
        samples = [sample(100, 0), {"tick": 104, "units": []}]
        kills = [(t, 1, "SCV", *spec["home"], "Zealot", False) for t in (100, 101, 108)]
        missing, legacy, empty = exchanges(samples, kills, spec, 1)
        self.assertIsNone(missing["observation"])
        self.assertIsNone(legacy["observation"]["enemies"][0]["friendly_orders"])
        self.assertEqual(empty["observation"]["enemies"], [])

    def test_raid_controls_maintain_the_same_home_contact(self):
        home, reserve, fight = [
            scenario(name + "-se") for name in ("home", "reserve", "roadraid")
        ]
        self.assertEqual(home["front"], fight["front"][-1:])
        self.assertEqual(
            reserve["front"], [w for w in fight["front"] if w["ally"]] + home["front"]
        )
        self.assertEqual(host_race("home-se", home), "Terran")
        for key, race in [("probes-nw", "Protoss"), ("drones-se", "Zerg")]:
            self.assertEqual(host_race(key, scenario(key)), race)

    def test_ling_waves_match_across_workers_and_a_second_front(self):
        for side in ("se", "nw"):
            contact = scenario("lings-" + side)["front"]
            for name, race in (
                ("probelings", "Protoss"),
                ("dronelings", "Zerg"),
                ("roadlings", "Terran"),
            ):
                key = name + "-" + side
                spec = scenario(key)
                self.assertEqual(spec["front"][-1:], contact)
                self.assertEqual(host_race(key, spec), race)
                if name == "roadlings":
                    self.assertEqual(
                        spec["front"][:-1], scenario("road-" + side)["front"]
                    )

    def test_reloading_worker_requires_damage_and_an_accepted_gather(self):
        gather = command(3666, 3, source=7)
        rows = [sample(0, 0), sample(4, 17, gather), sample(8, 13), sample(12, 21)]
        self.assertIsNone(worker_reloads(rows))
        for row in rows:
            row["units"][2].append(2)
        self.assertEqual(worker_reloads(rows), [])
        rows[1]["units"][2][5] = 40
        (move,) = worker_reloads(rows)
        self.assertEqual((move["worker"], move["tick"], move["next_swing"]), (3, 4, 12))
        rows[2]["units"].pop(2)
        self.assertIsNone(worker_reloads(rows)[0]["next_swing"])
        gather["code"] = 2
        self.assertEqual(worker_reloads(rows), [])

    def test_raid_review_requires_visible_contacts_and_preserves_missing_data(self):
        spec = scenario("home-nw")
        wave = spec["front"][-1]
        arrivals = [sample(i, 0) for i in range(0, wave["tick"] + 16, 4)]
        row = arrivals[-3]
        with self.assertRaisesRegex(ValueError, "visible raid"):
            defense(arrivals, spec)
        row["units"] = [[t, True, 73, *spec["home"], 150, 0] for t in (11, 12)]
        row["commands"] = [command(23, 1, 2, source=7), command(23, 3, source=2)]
        self.assertIsNone(defense(arrivals, spec)["scheduler_omissions"])
        row["omissions"] = []
        arrivals[-2]["omissions"] = [
            {"source": 7, "reason": "Claimed"},
            {"source": 2, "reason": "Budget"},
        ]
        result = defense(arrivals, spec)
        self.assertEqual(result["scheduler_omissions"], {"Claimed": 1})
        self.assertEqual(result["workers_sent"], 2)
        self.assertEqual(result["first_attack"], 100)
        self.assertEqual(result["initial_worker_distances"], [])
        x, y = spec["home"]
        row["units"].extend(
            [
                [21, False, 45, x + 3, y + 4, 45, 0],
                [22, False, 45, x, y + 1, 45, 0],
                [23, False, 18, x, y, 1500, 0],
            ]
        )
        self.assertEqual(
            defense(arrivals, spec)["initial_worker_distances"], [1.0, 5.0]
        )

    def test_worker_targets_distinguish_split_fire_from_missing_orders(self):
        spec = scenario("lings-nw")
        samples = [sample(tick, 0) for tick in range(0, 116, 4)]
        row = samples[25]
        row["units"] = [[t, True, 105, *spec["home"], 35, 0] for t in range(11, 17)]
        self.assertEqual(defense(samples, spec)["first_worker_targets"], [])
        row["commands"] = [command(23, 1, source=7)]
        self.assertIsNone(defense(samples, spec)["first_worker_targets"])
        row["commands"] = [
            command(23, 1, 2, source=7) | {"target": 11},
            command(23, 3, source=7) | {"target": 12},
            command(23, 4, source=7) | {"target": 11},
            command(23, 5, source=7, code=3),
            command(23, 6),
        ]
        samples[26]["commands"] = [command(23, 7, source=7)]
        self.assertEqual(defense(samples, spec)["first_worker_targets"], [3, 1])

    def test_front_deaths_exclude_home_and_preserve_ties_and_survivors(self):
        rows = [
            {"location": "home", "tick": 41, "lost_by": "own"},
            {"location": "front", "tick": 39, "lost_by": "own"},
            {"location": "front", "tick": 81, "lost_by": "enemy"},
            {"location": "front", "tick": 80, "lost_by": "enemy"},
        ]
        self.assertEqual(
            first_front_exchange(rows, 40), {"loss_after": None, "kill_after": 40}
        )
        rows.append({"location": "front", "tick": 80, "lost_by": "own"})
        self.assertEqual(
            first_front_exchange(rows, 40), {"loss_after": 40, "kill_after": 40}
        )

    def test_worker_contact_uses_accepted_orders_and_strict_home_deadline(self):
        def frame(tick, a, b, *orders):
            return {
                "tick": tick,
                "commands": orders,
                "units": [
                    [1, False, 45, 3, 4, 45, a, 11],
                    [2, False, 84, 3, 5, 40, b, 12],
                    [11, True, 105, 6, 8, 35, 0, None],
                    [12, True, 105, 3, 4.75, 35, 0, None],
                ],
            }

        first = command(23, 1, 2, source=7) | {"target": 11}
        switch = command(23, 1, source=7) | {"target": 12}
        samples = [
            frame(96, 0, 0),
            frame(100, 0, 0, first),
            frame(104, 0, 0, switch | {"code": 3}, switch | {"source": 2}),
            frame(108, 0, 0, switch),
            frame(112, 10, 0),
            frame(116, 6, 10),
        ]
        samples[1]["units"][1][7] = None
        deaths = [{"location": "front", "tick": 101}, {"location": "home", "tick": 116}]
        result = worker_contact(samples, 100, deaths)
        self.assertEqual(result["initial_workers"], [1, 2])
        self.assertEqual(result["first_swings"], [{"worker": 1, "tick": 112}])
        self.assertEqual(len(result["redirects"]), 1)
        change = result["redirects"][0]
        self.assertEqual(
            (change["old_hp_and_shields"], change["new_hp_and_shields"]), (35, 35)
        )
        self.assertEqual(
            (change["tick"], change["old_distance"], change["new_distance"]),
            (108, 5, 0.75),
        )
        self.assertEqual(len(worker_contact(samples, 100, [])["first_swings"]), 2)
        self.assertEqual(worker_contact(samples, None, [])["initial_workers"], [])
        samples[1]["units"][0].pop()
        self.assertIsNone(worker_contact(samples, 100, [])["redirects"])

    def test_late_reserve_attack_does_not_change_the_comparison_window(self):
        spec = scenario("reserve-nw")
        rows = [(t, 1, "SCV", *spec["home"], "Zealot", False) for t in (480, 484)]
        window = raid_window([sample(480, 0), sample(664, 10)], {1}, rows, 1, spec, 40)
        self.assertEqual(window["through"], 480)
        self.assertEqual(window["first_squad_cooldown"], 664)
        self.assertEqual(window["losses"]["own"]["worker_losses"], 1)

    def test_mirror_includes_the_raid_at_the_mining_base(self):
        left = scenario("roadraid-nw")
        right = scenario("roadraid-se")
        self.assertEqual(left["front"][:-1], scenario("road-nw")["front"])
        self.assertEqual(len(left["front"]), 10)
        self.assertEqual(left["front"][-1]["tick"], 96)
        for a, b in zip(left["front"], right["front"], strict=True):
            self.assertEqual(a, b | {"dx": -b["dx"], "dy": -b["dy"]})

    def test_delaying_the_fight_preserves_the_raid_offset(self):
        a = scenario("roadraid-nw", start=896)
        self.assertEqual(a["front"][0]["tick"], 896)
        self.assertEqual(a["front"][-1]["tick"], 952)

    def test_deaths_stay_with_their_fight_on_either_side(self):
        for side in ("nw", "se"):
            spec = scenario("roadraid-" + side)
            rows = [
                (116, 2, "SCV", *spec["home"], "Zealot", False),
                (120, 1, "Zealot", 82, 87, "Marine", False),
            ]
            parts = by_location(rows, spec, 2)
            self.assertEqual(parts["home"]["own"]["worker_losses"], 1)
            self.assertFalse(parts["home"]["enemy"]["losses"])
            self.assertEqual(parts["front"]["enemy"]["losses"], {"Zealot": 1})
            self.assertFalse(parts["front"]["own"]["losses"])

    def test_group_orders_count_only_successful_moves_by_friendly_reloaders(self):
        result = cycles(
            [
                sample(44, 0, command(23, 1), command(16, 1)),
                sample(48, 12, command(16, 1, 2, 3, 4)),
                sample(52, 8, command(16, 1, code=3), command(16, 1, source=1)),
                sample(56, 4),
                sample(60, 11),
            ],
            48,
            {1},
        )
        self.assertEqual(
            result,
            {
                "cooldown_rises": 2,
                "reload_moves": 1,
                "first_reload_move": (48, 1, 12),
                "shooters": 1,
            },
        )

    def test_passive_fire_is_not_a_controlled_fight(self):
        with self.assertRaisesRegex(ValueError, "attack order"):
            cycles([sample(44, 0, command(23, 2, 3)), sample(48, 12)], 48, {1})

    def test_gaps_and_initial_cooldowns_are_not_shots(self):
        gap = sample(52, 0)
        gap["units"] = []
        with self.assertRaisesRegex(ValueError, "firing cycle"):
            cycles(
                [sample(44, 8, command(23, 1)), sample(48, 4), gap, sample(56, 13)],
                48,
                {1},
            )
