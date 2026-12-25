import unittest
from types import SimpleNamespace
from unittest.mock import patch

from duel_advisor import attack_evidence, attack_log, attack_summary
from volley_choice import measure, run


class VolleyChoiceTest(unittest.TestCase):
    def test_auto_target_is_not_an_explicit_lock(self):
        actor = SimpleNamespace(
            tag=1,
            pos=SimpleNamespace(x=0, y=0),
            weapon_cooldown=6,
            orders=[SimpleNamespace(ability_id=23, target_unit_tag=2)],
        )
        enemy = SimpleNamespace(unit_type=110, pos=SimpleNamespace(x=5, y=0), health=28)
        log = [
            [8, 23, 1, [1], [6, 0], False],
            [80, 23, 2, [1], 2, False],
            [100, 23, 1, [1], 2, False],
            [120, 23, 1, [1], 2, False],
        ]
        samples = []
        for at in (100, 120):
            evidence = attack_evidence(
                attack_log(log)[1], at, actor, {2: enemy}, {110: "roach"}
            )
            self.assertEqual(evidence["target_distance"], 5)
            samples.append(
                {"actual": "target", "at_command": evidence, "contact": ["roach", 2]}
            )
        review = attack_summary(samples)["target"]
        self.assertEqual(review["same_active_target"], 2)
        self.assertEqual(review["same_last_input"], 1)
        self.assertEqual(review["same_contact_band"], 2)
        samples[0]["at_command"]["distance_band"] = 3
        self.assertEqual(attack_summary(samples)["target"]["same_contact_band"], 1)

    def test_count_only_confirmed_deaths_and_cooldown_rises(self):
        frames = {
            0: {1: [130, 4, 0, 0, 2], 2: [28, 0, 5, 0, 0]},
            4: {1: [130, 0, 1, 0, 2]},
            8: {1: [115, 29, 2, 0, 2]},
        }
        missing = measure(frames, {}, [1], [2], 2)
        self.assertIsNone(missing["net"])
        self.assertEqual(missing["kills"], 0)
        confirmed = measure(frames, {2: 8}, [1], [2], 2)
        self.assertEqual(confirmed["net"], 13)
        self.assertEqual(confirmed["target_death"], 8)
        self.assertEqual(confirmed["shots"], 1)
        self.assertEqual(confirmed["first_shot"], 8)
        self.assertEqual(confirmed["advance"], 2)

    @patch("volley_choice.play")
    def test_reject_mismatched_start_and_unstable_result(self, play):
        play.side_effect = [{"prefix": "a"}, {"prefix": "b"}]
        with self.assertRaisesRegex(ValueError, "states before"):
            run(None, None)
        play.side_effect = [{"prefix": "a"}] * 4 + [{"prefix": "a", "shots": 1}]
        with self.assertRaisesRegex(ValueError, "did not reproduce"):
            run(None, None)


class ComparisonTest(unittest.TestCase):
    def test_pair_on_start_and_do_not_double_count(self):
        from volley_results import summarize

        def report(retreat, prefix="start"):
            return {
                "build": 1,
                "map_sha256": "map",
                "case": {"hp": 28, "retreat": retreat},
                "trials": {
                    "keep": {"prefix": prefix, "result": {"net": 10}, "frames": {}},
                    "focus": {"prefix": prefix, "result": {"net": None}, "frames": {}},
                },
            }

        with (
            patch("volley_results.verify", side_effect=lambda r: r["trials"]),
            patch("volley_results.compare", return_value={}),
        ):
            self.assertEqual(summarize([report(True), report(False)])["starts"], 1)
            with self.assertRaisesRegex(ValueError, "different start"):
                summarize([report(True), report(False, "different")])
            with self.assertRaisesRegex(ValueError, "duplicate response"):
                summarize([report(True), report(True)])

    def test_drop_incomplete_health_from_each_arm_only(self):
        from volley_choice import ACTIONS
        from volley_results import compare

        trials = {
            k: {
                "result": {
                    "net": None if k == "focus" else 15,
                    "target_death": None,
                    "kills": 0,
                    "lost": 0,
                    "shots": 1,
                    "first_shot": 24,
                },
                "frames": {},
            }
            for k in ACTIONS
        }
        result = compare([trials])
        self.assertEqual(result["complete_health"], 0)
        self.assertIsNone(result["results"]["keep"]["net_health"])
        self.assertEqual(result["results"]["keep"]["shots"], 1)


class ControllerTest(unittest.TestCase):
    def test_guard_order_boundary_and_units(self):
        from volley_controller import translate

        direct = {"units": [1, 2], "queued": False, "target": 3, "ability": 23}
        self.assertEqual(translate([direct], [1, 2]), [([1, 2], 23, 3)])
        point = dict(direct, x=4, y=5, target=0)
        self.assertEqual(translate([point], [1, 2]), [([1, 2], 23, (4, 5))])
        for invalid in (
            dict(direct, units=[3]),
            dict(direct, queued=True),
            dict(direct, ability=0),
        ):
            with self.assertRaisesRegex(ValueError, "unsupported"):
                translate([invalid], [1, 2])

    def test_changed_frame_must_follow_the_order(self):
        from volley_results import first_change

        before = {
            "start_tick": 16,
            "orders": [],
            "frames": {"0": [1], "4": [1], "8": [1]},
        }
        after = {
            "start_tick": 16,
            "orders": [[20, [{"ability": 23}]]],
            "frames": {"0": [1], "4": [1], "8": [2]},
        }
        trials = {"before": before, "after": after}
        self.assertEqual(first_change(trials), 20)
        after["frames"]["4"] = [2]
        with self.assertRaisesRegex(ValueError, "divergence"):
            first_change(trials)
