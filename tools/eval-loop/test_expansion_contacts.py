"""Check the fixture matrix grounded in professional expansion contacts."""

from collections import Counter
from itertools import product
from unittest import TestCase

from drill_catalog import SOURCES, definitions
from mix_drills import TOOLS, arena_module

CATALOG = "eval-loop/expansion_contacts.json"
RACES = ("Protoss", "Terran", "Zerg")
VARIANTS = ("workers", "hall", "without")
LINE_ROSTERS = ("p1_units", "p1_natural_units")
ATTACKERS = ("p2_units", "p2_natural_units")


def roster(entries):
    counts = Counter()
    for kind, count, _, _ in entries:
        counts[kind] += count
    return counts


class ExpansionContactsTest(TestCase):
    @classmethod
    def setUpClass(cls):
        cls.path = TOOLS / CATALOG
        cls.cases = definitions(cls.path)
        cls.triplets = [
            tuple(
                cls.cases[f"sc2-def-pair-{own[0].lower()}v{enemy[0].lower()}-{variant}"]
                for variant in VARIANTS
            )
            for own, enemy in product(RACES, repeat=2)
        ]

    def test_registered_complete_matrix_and_orders(self):
        self.assertIn(CATALOG, SOURCES)
        self.assertEqual(len(self.cases), 27)
        self.assertEqual(
            {row["id"] for cases in self.triplets for row in cases}, set(self.cases)
        )
        for workers, hall, without in self.triplets:
            with self.subTest(case=workers["id"]):
                self.assertFalse(workers["p2_hall_focus_loops"])
                self.assertEqual(hall["p2_hall_focus_loops"], 56)
                self.assertFalse(without["p2_hall_focus_loops"])
                for key in ATTACKERS:
                    self.assertTrue(workers[key])
                    self.assertEqual(workers[key], hall[key])
                    self.assertEqual(workers[key], without[key])
                for key in LINE_ROSTERS:
                    self.assertEqual(workers[key], hall[key])

    def test_contact_origin_and_two_front_timing(self):
        anchors = set()
        for variants in self.triplets:
            with self.subTest(case=variants[0]["id"]):
                expected = variants[0]["origin_match_id"]
                self.assertRegex(expected, r"^[0-9a-f]{64}$")
                self.assertNotIn(expected, anchors)
                anchors.add(expected)
                for case in variants:
                    evidence = case["evidence"]
                    self.assertEqual(case["source"], "replay-review")
                    self.assertEqual(case["origin_match_id"], expected)
                    self.assertIn(evidence["side"], (1, 2))
                    self.assertGreater(evidence["expansion_loop"], 0)
                    separation = abs(
                        evidence["expansion_loop"] - evidence["other_loop"]
                    )
                    self.assertGreater(separation, 0)
                    self.assertLessEqual(separation, 12 * 22.4)
                    self.assertEqual(
                        evidence | {"available": True}, variants[0]["evidence"]
                    )

    def test_sensitivity_changes_access_for_the_same_attack(self):
        for workers, hall, without in self.triplets:
            with self.subTest(case=workers["id"]):
                self.assertEqual(
                    [row["evidence"]["available"] for row in (workers, hall, without)],
                    [True, True, False],
                )
                race = workers["our_race"]
                ability = {
                    "Protoss": "Blink",
                    "Terran": "Stim",
                    "Zerg": "Corrosive Bile",
                }[race]
                self.assertEqual(
                    workers["evidence"]["ability"],
                    "Stimpack" if race == "Terran" else ability,
                )
                self.assertFalse(without["p1_upgrades"])
                if race == "Zerg":
                    self.assertFalse(workers["p1_upgrades"])
                    self.assertFalse(hall["p1_upgrades"])
                    for key in LINE_ROSTERS:
                        expected = roster(workers[key])
                        ravagers = expected.pop("ravager")
                        self.assertGreater(ravagers, 0)
                        expected["roach"] += ravagers
                        self.assertEqual(expected, roster(without[key]))
                else:
                    self.assertEqual(workers["p1_upgrades"], [ability])
                    self.assertEqual(hall["p1_upgrades"], [ability])
                    for key in LINE_ROSTERS:
                        self.assertEqual(workers[key], without[key])

    def test_arena_validates_all_dual_mining_setups(self):
        arena = arena_module()
        specs = arena.load_scenarios(str(self.path))
        self.assertEqual(len(specs), len(self.cases))
        self.assertEqual(arena.validate_scenarios(specs), [])
        for case in specs:
            with self.subTest(case=case.id):
                self.assertTrue(case.use_main_base)
                self.assertEqual(case.scoring_mode, "mineral-defense")
                self.assertGreater(case.two_base_setup_loop, 336)
                for defenders in (case.p1_units, case.p1_natural_units):
                    self.assertEqual(
                        sum(
                            n
                            for kind, n, *_ in defenders
                            if arena.UNIT_IDS[kind] in arena.WORKER_IDS
                        ),
                        14,
                    )
