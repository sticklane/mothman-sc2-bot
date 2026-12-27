import unittest

from worker_intrusion import APPROACHES, ATTACKERS, reactive_walk, scenario, torches


class WorkerIntrusion(unittest.TestCase):
    def test_mass_wave_changes_both_arrivals_and_preserves_direction(self):
        for case, dx in APPROACHES.items():
            for attacker, kind in ATTACKERS.items():
                waves = scenario(case, attacker=attacker, offset=-112)["front"]
                self.assertEqual([w["tick"] for w in waves], [864, 1120])
                self.assertEqual([w["count"] for w in waves], [12, 1])
                self.assertEqual(
                    {(w["kind"], w["dx"], w["dy"]) for w in waves}, {(kind, dx, -8)}
                )

    def test_change_size_preserves_the_last_arrival(self):
        for n in (5, 13, 15, 16):
            waves = scenario("side", attackers=n)["front"]
            self.assertEqual([w["count"] for w in waves], [n - 1, 1])
            self.assertEqual([w["tick"] for w in waves], [976, 1232])

    def test_mass_options_leave_independent_scout_controls_alone(self):
        for case in ("pair", "pass", "scv", "probe", "near", "drone"):
            self.assertEqual(
                scenario(case), scenario(case, attacker="SCV", offset=112, attackers=15)
            )


class TorchesContact(unittest.TestCase):
    def setUp(self):
        trial = torches("hit-walk")
        (self.plan,) = trial.pop("worker_walk")
        self.assertEqual(trial, torches("contact"))
        self.report = {"actor_tag": 11, "first_hit": {"tick": 2064}}
        self.frames = [
            {"tick": 2064, "units": [[11, True, 104, 129, 160]]},
            {
                "tick": 2076,
                "units": [[11, True, 104, 129.5, 160], [22, False, 84, 129, 161]],
            },
        ]
        self.evidence = {
            "worker_walk_orders": [
                [2064, 2000, 11, 3666, 33],
                [2076, 2000, 11, 23, 22],
            ],
            "worker_walk_observed": [
                [2068, 11, 1183, 33, 0],
                [2080, 11, 3674, 22, 0.2],
            ],
        }

    def review(self):
        return reactive_walk(self.frames, self.evidence, self.report, self.plan)

    def test_contact_and_walk_differ_only_by_the_maneuver(self):
        self.assertGreater(self.review()["progress"], 0)
        self.assertFalse(torches("pass")["focus"])
        self.assertNotIn("worker_walk", torches("drone"))

    def test_a_cooldown_rise_alone_is_insufficient(self):
        for hit in (None, {"tick": 2092}):
            self.report["first_hit"] = hit
            with self.assertRaisesRegex(ValueError, "worker contact"):
                self.review()

    def test_a_mining_order_without_motion_does_not_count(self):
        self.frames[1]["units"][0][3] = 129
        with self.assertRaisesRegex(ValueError, "no progress"):
            self.review()

    def test_reject_incomplete_or_retargeted_walk(self):
        self.evidence["worker_walk_observed"][1][3] = 44
        with self.assertRaisesRegex(ValueError, "not observed"):
            self.review()
        self.evidence["worker_walk_observed"].pop()
        with self.assertRaisesRegex(ValueError, "incomplete"):
            self.review()

    def test_reject_a_building_on_return(self):
        self.frames[1]["units"][1][2] = 62
        with self.assertRaisesRegex(ValueError, "worker target"):
            self.review()


    def test_foundation_cases_share_the_late_side_contact(self):
        control = torches("foundation")
        walk = torches("foundation-walk")
        (plan,) = walk.pop("worker_walk")
        self.assertEqual(control, walk)
        (arrival,) = control["front"]
        self.assertEqual((arrival["tick"], arrival["count"]), (2176, 1))
        self.assertEqual(plan["spawn"], arrival["tick"])
        self.assertEqual(plan["cycles"], [])
        self.assertEqual(plan["after_hit"], 12)
        passing = torches("foundation-pass")
        self.assertEqual(passing["front"], control["front"])
        self.assertTrue(control["focus"])
        self.assertFalse(passing["focus"])
        self.assertIn("withdraw", passing)
        self.assertNotIn("worker_walk", passing)
