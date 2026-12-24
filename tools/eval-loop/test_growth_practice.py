import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from growth_practice import capture, check_profile, opening_orders, worker_orders


class StandardProfileTest(unittest.TestCase):
    def test_departure_and_tech_are_independent(self):
        with (
            TemporaryDirectory() as directory,
            patch("growth_practice.run_match", return_value={}) as run,
        ):
            root = Path(directory)
            (root / "AcropolisAIE_v4.SC2Map").touch()
            for race in "ZPT":
                case = {"mu": race + "vT", "map": "AcropolisAIE", "id": 1}
                capture(root / "matchplay", root, root, case)
                flags = run.call_args.kwargs
                self.assertTrue(flags["wait_for_support"])
                self.assertEqual(flags["support_tech"], race != "Z")
                report = {"race": run.call_args.args[2], "wait_for_support": True}
                if flags["support_tech"]:
                    report["support_tech"] = {}
                check_profile(report)
                with self.assertRaisesRegex(ValueError, "standard profile"):
                    check_profile(report | {"wait_for_support": False})
            with self.assertRaisesRegex(ValueError, "standard profile"):
                check_profile(
                    {"race": "Zerg", "wait_for_support": True, "support_tech": {}}
                )


class WorkerOrdersTest(unittest.TestCase):
    def test_only_accepted_orders_and_new_sites(self):
        def frame(tick, ability=1006, code=1):
            return {"tick": tick, "commands": [{"ability": ability, "code": code}]}

        frames = [frame(4), frame(8, code=8), frame(12, 524), frame(16), frame(20)]
        sites = [
            ("Nexus", 0, 0, None),
            ("Assimilator", 4, 12, None),
            ("Nexus", 8, 16, 20),
            ("Nexus", 16, None, 20),
            ("Nexus", 20, None, None),
        ]
        done, lost, pending = worker_orders("Protoss", frames, sites)
        self.assertEqual((done["previous"], done["during"], done["next"]), (4, [], 16))
        self.assertIsNone(lost["completed"])
        self.assertEqual((lost["during"], lost["next"]), ([16], 20))
        self.assertEqual((pending["during"], pending["next"]), ([20], None))


class OpeningOrderTest(unittest.TestCase):
    def test_separate_defense_and_an_accepted_order_at_the_enemy_main(self):
        def order(tick, ability, source=1, point=None, code=1):
            cmd = {
                "ability": ability,
                "code": code,
                "source": source,
                "point": point,
                "tags": [17, 18],
            }
            return {"tick": tick, "commands": [cmd], "bank": tick + 200}

        frames = [
            order(4, 1152, code=44),
            order(8, 1152),
            order(12, 1343),
            order(16, 23, 2, [51.5, 25.5]),
            order(20, 23, 2, [42.5, 40.5], 113),
            order(24, 23, 3, [42.5, 40.5]),
            order(28, 1343),
            order(32, 23, 2, [42.5, 40.5]),
            order(36, 1343),
            order(40, 23, 2, [42.5, 40.5]),
        ]
        self.assertEqual(
            opening_orders("Zerg", frames, [42, 40]),
            {
                "expansion": 8,
                "bank_at_expansion": 208,
                "first_basic": 12,
                "army_point": 16,
                "enemy_main": 32,
                "main_group": 2,
                "basic_orders_by_main": 2,
            },
        )

    def test_defense_does_not_imply_departure(self):
        for race, hall, unit in (("Terran", 318, 560), ("Protoss", 880, 916)):
            commands = [{"code": 1, "ability": n, "source": 1} for n in (hall, unit)]
            commands.append({"code": 1, "ability": 23, "source": 2, "point": [6, 7]})
            row = opening_orders(race, [{"tick": 4, "commands": commands}], [42, 40])
            self.assertEqual(row["expansion"], 4)
            self.assertEqual(row["first_basic"], 4)
            self.assertEqual(row["army_point"], 4)
            self.assertIsNone(row["enemy_main"])
            self.assertIsNone(row["main_group"])
            self.assertIsNone(row["basic_orders_by_main"])
