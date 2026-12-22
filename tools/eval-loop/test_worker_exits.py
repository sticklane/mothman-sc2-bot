import unittest
from types import SimpleNamespace
from unittest.mock import patch

import worker_exits as exits


def worker(hp, x=0, order=23):
    return hp, (x, 0), order


def command(ability, result=1):
    return {"units": [7], "ability": ability, "result": result}


class WorkerExitTest(unittest.TestCase):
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
