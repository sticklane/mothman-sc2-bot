import unittest

from worker_intrusion import APPROACHES, ATTACKERS, scenario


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
