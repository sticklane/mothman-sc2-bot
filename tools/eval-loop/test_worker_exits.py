import unittest
from types import SimpleNamespace
from unittest.mock import patch

import worker_exits as exits


def worker(hp, x=0, order=23):
    return hp, (x, 0), order


def command(ability, result=1):
    return {"units": [7], "ability": ability, "result": result}


class WorkerExitTest(unittest.TestCase):
    def test_cargo_stays_with_origin_and_loss_does_not_imply_delivery(self):
        trips = exits.MiningTrips({"main": {"xy": [0, 0]}, "natural": {"xy": [25, 0]}})
        a, b = worker(40, 0, 298), worker(40, 25, 0)
        trips.sample(0, {1: a, 2: b}, {2})
        trips.sample(4, {1: b, 2: b, 3: a}, {1, 2, 3})
        trips.sample(12, {1: b, 3: a}, set())
        trips.sample(16, {1: b}, {1})
        main, natural = (trips.report()[k] for k in ("main", "natural"))
        self.assertEqual(main["workers"], 1)
        self.assertEqual(main["worker_loops"], 16)
        self.assertEqual(main["idle_loops"], 12)
        self.assertEqual(main["idle_loaded_loops"], 8)
        self.assertEqual(main["pickups"], 2)
        self.assertEqual(main["unloads"], 1)
        self.assertEqual(main["final_cargo"], 1)
        self.assertEqual(natural["worker_loops"], 12)
        self.assertEqual(natural["loaded_before_loss"], 1)
        self.assertEqual(natural["unloads"], 0)
        self.assertEqual(natural["initial_cargo"], 1)
        self.assertEqual(natural["final_cargo"], 0)

    def test_mining_with_no_base_assignment_or_cargo(self):
        trips = exits.MiningTrips(None)
        trips.sample(20, {1: worker(40)}, set())
        self.assertEqual(trips.report()["all"]["unloads"], 0)

    def test_restarts_include_unhurt_workers_and_first_move_at_release(self):
        group = dict(command(16), units=[7, 8, 9])
        sent = {
            "16": [command(16), dict(command(16), units=[8], queued=True)],
            "4": [group],
            "8": [dict(group, ability=3666), command(16, 9)],
            "12": [command(295)],
            "20": [group],
        }
        frames = iter((t, {7: worker(40), 8: worker(40)}) for t in range(4, 20, 4))
        report = exits.trace(frames, sent)
        self.assertEqual(
            report["mining_restarts"],
            [
                {"tag": 7, "gather": 8, "move_after_loops": 8},
                {"tag": 8, "gather": 8},
            ],
        )

    def test_restarts_require_both_accepted_requests_inside_the_drill(self):
        sent = {
            "0": [command(16)],
            "4": [command(3666), command(16, 9)],
            "8": [command(3666), command(16), command(3666, 9)],
        }
        self.assertEqual(exits.mining_restarts(sent, 4, 8, {7}), [])

    def test_first_accepted_order_after_damage(self):
        frames = iter(
            [
                (0, {7: worker(40)}),
                (4, {7: worker(35)}),
                (8, {7: worker(30)}),
                (12, {7: worker(25)}),
                (28, {7: worker(20, 2, 298), 8: worker(40)}),
            ]
        )
        report = exits.trace(
            frames, {"4": [command(16, 9)], "8": [command(3666)], "12": [command(23)]}
        )
        self.assertEqual(report["alive"], 1)
        self.assertEqual(report["harvesting"], 1)
        (row,) = report["first_damage"]
        self.assertEqual((row["hit"], row["issued"], row["response"]), (4, 8, "gather"))
        self.assertEqual(row["next_command"], [12, 23])
        self.assertEqual(row["observed_order"], 298)
        self.assertEqual(row["displacement"], 2)

    def test_loss_during_walk_is_not_zero_movement(self):
        frames = iter([(0, {7: worker(40)}), (4, {7: worker(20)}), (24, {})])
        report = exits.trace(frames, {"4": [command(16)]})
        (row,) = report["first_damage"]
        self.assertEqual(row["lost"], 24)
        self.assertFalse(row["alive"])
        self.assertNotIn("displacement", row)

    def test_late_or_incomplete_response(self):
        for end, expected in ((12, "incomplete"), (32, "none")):
            frames = iter(
                [(0, {7: worker(40)}), (4, {7: worker(20)}), (end, {7: worker(20)})]
            )
            report = exits.trace(frames, {"32": [command(16)]})
            self.assertEqual(report["first_damage"][0]["response"], expected)

    def test_same_approach_ignores_tags_and_post_hit_orders(self):
        def trial(tag, later):
            return exits.trace(
                iter(
                    [
                        (0, {tag: worker(40), 3: worker(40, 1)}),
                        (4, {3: worker(40, 1), tag: worker(30)}),
                        (8, {tag: worker(30, 2, later), 3: worker(40, 1)}),
                    ]
                ),
                {},
            )

        a, b = trial(1, 16), trial(8, 3666)
        self.assertEqual(exits.approach_difference(a, b), {})
        self.assertEqual(a["first_damage"][0]["order_at_hit"], 23)
        self.assertEqual(a["first_hit_elapsed"], 4)

    def test_shifted_start_and_different_approach(self):
        a = exits.trace(iter([(8, {7: worker(40)}), (12, {7: worker(30)})]), {})
        b = exits.trace(
            iter([(4, {7: worker(40)}), (8, {7: worker(40, 1)}), (12, {})]), {}
        )
        self.assertEqual(
            exits.approach_difference(a, b),
            {
                "release_loop": [8, 4],
                "worker_state_at": 4,
                "first_hit_timing": [4, 8],
            },
        )
        self.assertIsNone(b["first_damage"][0]["order_at_hit"])

    def test_missing_frame_and_no_damage(self):
        a = exits.trace(iter([(0, {7: worker(40)}), (8, {7: worker(40)})]), {})
        b = exits.trace(
            iter([(0, {7: worker(40)}), (4, {7: worker(40)}), (8, {7: worker(40)})]), {}
        )
        self.assertEqual(exits.approach_difference(a, b), {"missing_sample_at": 4})
        self.assertIsNone(a["first_hit_elapsed"])

    @patch("worker_exits.review")
    def test_opposite_start_and_missing_seed_are_not_pairs(self, review):
        run = {"map": "A", "engine": "SC2", "opponent_mode": "dummy"}
        row = {
            "p1_start_xy": [1, 2],
            "p1_start_types": {"probe": 12},
            "p2_start_types": {"zergling": 18},
            "allow_macro": False,
            "pass_net_econ_min": 540,
        }
        a = (run, None, row)
        b = (run, None, dict(row, p1_start_xy=[2, 1]))
        result = exits.compare({("d", 1): a, ("d", 2): a}, {("d", 1): b})
        self.assertEqual(result["pairs"], [])
        self.assertEqual(len(result["skipped"]), 2)
        review.assert_not_called()

    @patch("worker_exits.review")
    def test_mining_protocol_and_retargeting(self, review):
        run = {"map": "A", "engine": "SC2", "opponent_mode": "dummy"}
        row = {
            "p1_start_xy": [1, 2],
            "p1_start_types": {"probe": 12},
            "p2_start_types": {"zergling": 18},
            "allow_macro": False,
            "pass_net_econ_min": 540,
        }

        def side(n):
            return run, None, dict(row, mining_setup={"errors": [], "retargeted": n})

        changed = dict(row, p2_upgrades=["MetabolicBoost"])
        key = ("raid", 3)
        dropped = exits.compare({key: side(1)}, {key: (run, None, changed)})
        self.assertEqual(dropped["skipped"], [[key, ["p2_upgrades"]]])
        review.assert_not_called()
        review.side_effect = [
            dict(
                exits.trace(iter([(0, {1: worker(40)})]), {}), minerals=0, passed=False
            )
            for _ in range(2)
        ]
        a = {("a", 1): side(1), ("b", 2): side(2)}
        b = {("a", 1): side(2), ("b", 2): (run, None, row)}
        report = exits.compare(a, b)
        self.assertEqual(
            report["skipped"], [[("b", 2), ["different mining protocols"]]]
        )
        self.assertEqual(
            report["pairs"][0]["approach_differences"], {"mining_setup": ["retargeted"]}
        )
        self.assertEqual(report["pairs_with_approach_differences"], 1)
        self.assertEqual(report["totals"]["before"]["workers"], 1)

    def test_reentry_after_quiet_window_counts_each_shielded_worker_once(self):
        def check(shield, maximum):
            def state(hp, order):
                return {7: (*worker(hp, order=order), (shield, maximum))}

            frames = iter(
                [
                    (0, state(40, 23)),
                    (4, state(20, 23)),
                    (36, state(20, 23)),
                    (60, state(20, 298)),
                    (68, state(20, 298)),
                    (72, state(20, 23)),
                    (80, {}),
                ]
            )
            return exits.trace(
                frames,
                {
                    "36": [command(3666)],
                    "60": [command(23, 9)],
                    "68": [command(23)],
                    "72": [command(23)],
                },
            )

        report = check(0, 20)
        self.assertEqual(report["workers_ordered_back_to_attack"], 1)
        self.assertEqual(report["workers_ordered_back_without_shields"], 1)
        row = report["first_damage"][0]
        self.assertEqual(row["response"], "none")
        self.assertEqual(row["attack_without_shields"]["tick"], 68)
        self.assertEqual(row["attack_without_shields"]["last_exit"], 36)
        self.assertFalse(row["alive"])
        self.assertEqual(check(1, 20)["workers_ordered_back_without_shields"], 0)
        self.assertEqual(check(0, 0)["workers_ordered_back_without_shields"], 0)

    def test_return_context_uses_visible_units_and_live_batteries(self):
        def unit(x, team=4, visible=1, fake=False, power=True, energy=20, progress=1):
            return SimpleNamespace(
                display_type=visible,
                alliance=team,
                unit_type=1910 if team == 1 else 105,
                is_hallucination=fake,
                is_powered=power,
                energy=energy,
                build_progress=progress,
                pos=SimpleNamespace(x=x, y=0),
            )

        hidden = [
            unit(0, visible=2),
            unit(0, fake=True),
            unit(1, 1, power=False),
            unit(2, 1, energy=0),
            unit(1, 1, progress=0.4),
        ]
        info = exits.return_context(hidden, (0, 0))
        self.assertIsNone(info["nearest_visible_enemy"])
        self.assertIsNone(info["nearest_powered_battery"])
        info = exits.return_context(hidden + [unit(8), unit(3), unit(5, 1)], (0, 0))
        self.assertEqual(info["nearest_visible_enemy"], {"type": 105, "distance": 3})
        self.assertEqual(info["nearest_powered_battery"], {"energy": 20, "distance": 5})

    def test_repeated_attack_is_one_return_until_next_accepted_exit(self):
        def state(hp, order, cooldown=0):
            return {7: (hp, (1, 2), order, (0, 20), cooldown)}

        report = exits.trace(
            iter(
                [
                    (0, state(40, 23)),
                    (4, state(20, 23, 16)),
                    (8, state(20, 298, 12)),
                    (12, state(20, 23, 8)),
                    (16, state(20, 23, 4)),
                    (20, state(20, 16)),
                    (24, state(20, 23, 19)),
                    (28, state(10, 23, 15)),
                    (32, {}),
                ]
            ),
            {
                "4": [command(3666)],
                "8": [command(23)],
                "12": [command(16, 9), command(23)],
                "16": [command(16)],
                "20": [command(23)],
                "28": [command(23)],
            },
        )
        self.assertEqual(report["workers_ordered_back_to_attack"], 1)
        (row,) = report["first_damage"]
        self.assertEqual(report["return_orders"], 2)
        self.assertEqual(report["returns_with_cooldown_rise"], 1)
        self.assertEqual(report["returns_with_observed_attack"], 2)
        self.assertEqual(report["lost_during_return"], 1)
        self.assertEqual(report["lost_after_return_exit"], 0)
        first, second = row["returns"]
        self.assertEqual((first["tick"], first["observed_attack"]), (8, 12))
        self.assertEqual((first["end"], first["reason"]), (16, "exit"))
        self.assertEqual(first["exit_ability"], 16)
        self.assertEqual(first["cooldown_rises"], [])
        self.assertNotIn("damage", first)
        self.assertEqual((second["tick"], second["last_exit"]), (20, 16))
        self.assertEqual((second["end"], second["reason"]), (32, "lost"))
        self.assertEqual(second["cooldown_rises"], [24])
        self.assertEqual(second["damage"], 28)
        self.assertEqual(second["last_health"], 10)
        self.assertEqual(row["before_loss"]["workers_attacking"], 1)

    def test_end_of_capture_does_not_confirm_an_attack(self):
        frames = iter(
            [
                (0, {7: worker(40)}),
                (4, {7: worker(20)}),
                (8, {7: worker(20, order=298)}),
            ]
        )
        result = exits.trace(frames, {"4": [command(16)], "8": [command(23)]})
        (event,) = result["first_damage"][0]["returns"]
        self.assertEqual(event["reason"], "capture_end")
        self.assertNotIn("observed_attack", event)
        self.assertIsNone(event["cooldown_rises"])

    def test_death_after_exit_uses_last_observed_orders(self):
        frames = iter(
            [
                (0, {7: worker(40)}),
                (4, {7: worker(20)}),
                (8, {7: worker(20, order=298)}),
                (12, {7: worker(15)}),
                (16, {7: worker(5, order=298), 9: worker(40, order=16)}),
                (24, {}),
            ]
        )
        result = exits.trace(
            frames, {"4": [command(16)], "8": [command(23)], "12": [command(3666)]}
        )
        (row,) = result["first_damage"]
        (event,) = row["returns"]
        self.assertEqual(event["reason"], "exit")
        self.assertEqual(event["damage"], 12)
        self.assertEqual(event["last_health"], 15)
        self.assertEqual(result["lost_after_return_exit"], 1)
        self.assertEqual(result["lost_without_worker_attack_order"], 1)
        self.assertEqual(result["returns_with_damage"], 1)
        self.assertEqual(row["lost"], 24)
        self.assertEqual(
            row["before_loss"],
            {
                "tick": 16,
                "order": 298,
                "health": 5,
                "position": (0, 0),
                "workers": 2,
                "workers_attacking": 0,
            },
        )

    def test_worker_reach_includes_radii_and_counts_each_worker_once(self):
        def unit(kind, team, x, hp, shield=0, visible=1, fake=False):
            return SimpleNamespace(
                unit_type=kind, alliance=team, pos=SimpleNamespace(x=x, y=0),
                radius=0.375, health=hp, shield=shield, display_type=visible,
                is_hallucination=fake,
            )

        units = [
            unit(104, 1, 0, 30), unit(104, 1, 6, 40),
            unit(84, 4, 1.0, 10, 15), unit(84, 4, -0.9, 10, 5),
            unit(84, 4, 6.1, 20, visible=2), unit(84, 4, 6.2, 20, fake=True),
        ]
        self.assertIsNone(exits.worker_contact(units, {104: 0.25}))
        contact = exits.worker_contact(units, {104: 0.25, 84: 0.2})
        self.assertEqual(contact["ours"], dict(workers=2, hp=70, in_range=1, hp_in_range=30))
        self.assertEqual(contact["visible_enemy"], dict(workers=2, hp=40, in_range=1, hp_in_range=15))

    @patch("worker_exits.review")
    def test_matched_totals_separate_opening_drift_from_later_orders(self, review):
        run = dict(map="A", engine="SC2", opponent_mode="dummy")
        row = dict(
            p1_start_xy=[1, 2], p1_start_types={"drone": 1}, p2_start_types={"probe": 1},
            allow_macro=False, pass_net_econ_min=0, duel_seed=42, start_loop=148,
            mining_line=dict(standard=True, all_mining=True, loop=148, workers=1),
            mining_setup=dict(seed=42, loop=148, errors=[], dispatch={"loop": 140},
                              attackers=[1], defenders=[2], miners=[3]),
        )
        bad = dict(row, mining_setup=dict(row["mining_setup"], miners=[4]))
        stale = dict(row, start_loop=152)
        self.assertFalse(exits.verified_opening(stale))
        sides = {("rush", 42): (run, None, row), ("control", 42): (run, None, row)}
        other = dict(sides)
        other[("control", 42)] = (run, None, bad)
        review.side_effect = [
            dict(exits.trace(iter([(148, {1: worker(40, x)})]), {}), minerals=25, passed=True)
            for x in (0, 1, 0, 1)
        ]
        result = exits.compare(sides, other)
        self.assertEqual(result["matched_openings"], 1)
        self.assertEqual(result["totals"]["before"]["minerals"], 50)
        self.assertEqual(result["matched_totals"]["after"]["minerals"], 25)
        self.assertTrue(result["pairs"][1]["approach_differences"])
        other = {key: (run, None, dict(row, p2_worker_micro="cooldown-weave-kite")) for key in sides}
        self.assertEqual(len(exits.compare(sides, other)["skipped"]), 2)

    def test_worker_line_at_visible_enemy_changes(self):
        def unit(kind, alliance=4, visible=1, fake=False):
            return SimpleNamespace(
                unit_type=kind,
                alliance=alliance,
                display_type=visible,
                is_hallucination=fake,
            )

        workers = {7: worker(30), 8: worker(10, order=298)}
        samples = []
        pack = [unit(105), unit(105), unit(84, alliance=1), unit(105, fake=True)]
        exits.sample_line(samples, 0, pack, workers)
        exits.sample_line(samples, 4, pack, {7: worker(25)})
        exits.sample_line(
            samples, 8, [unit(105), unit(105, visible=2)], {7: worker(15)}
        )
        exits.sample_line(samples, 12, [unit(110)], {7: worker(10)})
        exits.sample_line(samples, 16, [], {})
        self.assertEqual([s["tick"] for s in samples], [0, 8, 12, 16])
        self.assertEqual(samples[0]["visible_by_type"], {105: 2})
        self.assertEqual(samples[0]["health_and_shields"], 40)
        self.assertEqual(samples[0]["attacking"], 1)
        self.assertEqual(samples[0]["harvesting"], 1)
        self.assertEqual(samples[1]["workers"], 1)
        self.assertEqual(samples[1]["visible_by_type"], {105: 1})
        self.assertEqual(samples[-1]["visible_by_type"], {})
