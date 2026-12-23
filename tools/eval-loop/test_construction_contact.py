import unittest

from construction_contact import FIRST_PRODUCTION, construction


def frame(tick, *units, commands=()):
    return {"tick": tick, "units": units, "commands": commands}


def order(ability, tag, point):
    return {"source": 1, "ability": ability, "code": 1, "tags": [tag], "point": point}


class ConstructionTest(unittest.TestCase):
    def test_supply_needs_a_matching_start_even_after_an_accepted_order(self):
        for race, ability, worker, structure in (
            ("Terran", 319, 45, 19),
            ("Protoss", 881, 84, 60),
        ):
            with self.subTest(race=race):
                builder = [1, False, worker, 4, 8]
                attempts = [
                    frame(12, builder, commands=[order(ability, 1, [10, 8])]),
                    frame(
                        16,
                        builder,
                        [2, True, 105, 11.25, 8],
                        commands=[order(ability, 1, [14, 8])],
                    ),
                    frame(20, [3, False, structure, 10, 8]),
                ]
                errors = {f"Some({ability})/Some(ActionResult(208))": 1}
                failed = construction(attempts, race, errors, supply=True)
                self.assertIsNone(failed["first_foundation"])
                self.assertNotIn("first_enemy_center", failed["orders"][0])
                attempts.append(frame(24, [4, False, structure, 14, 8]))
                result = construction(attempts, race, errors, supply=True)
                self.assertEqual(result["delay"], 12)
                self.assertTrue(result["present_at_cutoff"])
                self.assertEqual(result["orders"][-1]["foundation"], 4)

    def test_retries_keep_the_full_delay_and_the_original_blocker(self):
        worker = [1, False, 45, 4, 8]
        samples = [
            frame(12, worker, commands=[order(321, 1, [10, 8])]),
            frame(16, worker, [2, True, 73, 9, 7]),
            frame(20, worker, commands=[order(321, 1, [14, 8])]),
            frame(24, [5, False, 21, 10, 8]),
            frame(28, [6, False, 21, 14, 8]),
        ]
        errors = {"Some(321)/Some(ActionResult(44))": 1}
        result = construction(samples, "Terran", errors)
        self.assertEqual(result["delay"], 16)
        self.assertEqual(result["orders"][0]["first_enemy_center"], 16)
        self.assertEqual(result["orders"][1]["foundation"], 6)
        self.assertEqual(result["delayed_errors"], errors)

    def test_an_order_or_an_unrelated_foundation_cannot_prove_success(self):
        for race, (ability, kind, worker) in FIRST_PRODUCTION.items():
            with self.subTest(race=race):
                samples = [
                    frame(
                        8,
                        [1, False, worker, 8, 8],
                        commands=[order(ability, 1, [6, 6])],
                    ),
                    frame(12, [2, True, kind, 6, 6], [3, False, kind, 12, 6]),
                ]
                self.assertIsNone(construction(samples, race, {})["first_foundation"])
                samples.append(frame(16, [4, False, kind, 6, 6]))
                self.assertEqual(
                    construction(samples, race, {})["first_foundation"], 16
                )

    def test_only_the_original_foundation_gets_survival_credit(self):
        samples = [frame(4, [1, False, 104, 1, 2], commands=[order(1155, 1, [3, 4])])]
        self.assertIsNone(construction(samples, "Zerg", {})["present_at_cutoff"])
        samples.append(frame(8, [2, False, 89, 3, 4]))
        self.assertTrue(construction(samples, "Zerg", {})["present_at_cutoff"])
        samples.append(frame(12, [3, False, 89, 3, 4]))
        self.assertFalse(construction(samples, "Zerg", {})["present_at_cutoff"])

    def test_unrelated_errors_and_unobserved_builders_stop_review(self):
        with self.assertRaisesRegex(ValueError, "delayed errors"):
            construction([], "Terran", {"Some(319)/Some(ActionResult(44))": 1})
        with self.assertRaisesRegex(ValueError, "missing construction worker"):
            construction([frame(8, commands=[order(321, 9, [1, 1])])], "Terran", {})
