import unittest

from front_comparison import compare


def trial(active=None):
    groups = []
    for i in (1, 2):
        assigned = active in (None, i)
        tags = [i * 10, i * 10 + 1]
        orders = [[4, 23, tags, i, False]] if assigned else []
        groups.append(
            {
                "center": [40 * i, 4],
                "guards": tags,
                "attackers": [i, i + 3, i + 6],
                "commands": len(orders),
                "orders": orders,
                "first_proposal": 4 if assigned else None,
                "first_order": 4 if assigned else None,
                "first_cooldown": 8,
                "first_damage": 8,
                "guards_lost": [],
                "confirmed_kills": [i],
                "initial": [[0]] * 5,
                "camera_visits": 4,
                "unfunded_or_filtered_frames": 0,
            }
        )
    return {
        "active_site": active,
        "fronts": groups,
        "status": "verified",
        "race": "Terran",
        "requested": "Random",
        "issued": 0,
        "completed": 272,
        "workers": 13,
        "started": 12,
        "production_orders": 1,
        "charged_events": 1 if active else 2,
        "caps": [60, 30, 120],
        "binary_sha256": "build",
        "seed": 789,
    }


class Comparison(unittest.TestCase):
    def test_compare_by_site_and_report_first_lost_order(self):
        live = trial()
        live["fronts"][1].update(
            orders=[], commands=0, first_order=None, unfunded_or_filtered_frames=1
        )
        live["charged_events"] -= 1
        rows = compare(live, [trial(2), trial(1)])["sites"]
        self.assertIsNone(rows[0]["first_order_change"])
        self.assertIsNone(rows[1]["first_order_change"]["all"])
        self.assertEqual(rows[1]["unfunded_or_filtered_frames"], [0, 1])

    def test_reject_different_controlled_or_passive_roster(self):
        for i in range(2):
            changed = trial(1)
            changed["fronts"][i]["initial"][0] = [1]
            with self.assertRaisesRegex(ValueError, "different opening"):
                compare(trial(), [changed, trial(2)])

    def test_old_worker_charge_is_valid_only_on_legacy_runs(self):
        live, left, right = trial(), trial(1), trial(2)
        for report in (live, left, right):
            del report["production_orders"]
            report["charged_events"] += 1
        compare(live, [left, right])
        with self.assertRaises(ValueError):
            compare(live, [trial(1), right])

    def test_reject_incomplete_or_mixed_runs(self):
        for controls in (
            [trial(1)],
            [trial(2), trial(2)],
            [trial(1), trial()],
            [trial(1), dict(trial(2), binary_sha256="another")],
            [trial(1), dict(trial(2), charged_events=2)],
            [trial(1), dict(trial(2), production_orders=0)],
            [trial(1), dict(trial(), active_site=2)],
        ):
            with self.assertRaises(ValueError):
                compare(trial(), controls)
