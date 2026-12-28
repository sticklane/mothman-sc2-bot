import unittest
from pathlib import Path

from micro_coverage import concurrent, supplement
from mix_drills import arena_module

MARINE = {
    "name": "Marine",
    "slug": "marine",
    "race": "T",
    "role": "ranged",
    "air": False,
    "domain": {3},
}
ZEALOT = {
    "name": "Zealot",
    "slug": "zealot",
    "race": "P",
    "role": "melee",
    "air": False,
    "domain": {1},
}
STALKER = {
    "name": "Stalker",
    "slug": "stalker",
    "race": "P",
    "role": "ranged",
    "air": False,
    "domain": {3},
}
PHOENIX = {
    "name": "Phoenix",
    "slug": "phoenix",
    "race": "P",
    "role": "ranged",
    "air": True,
    "domain": {2},
}
UNITS = {u["slug"]: u for u in (MARINE, ZEALOT, STALKER, PHOENIX)}


def player(origin, own, enemy, commands=(), matchup="PvT"):
    return {
        "sha": origin,
        "cohort": "pro",
        "match": matchup,
        "side": 1,
        "map": "Acropolis",
        "patch": "5.0.15",
        "rows": [[100, "Field", 0, 0, 0, 3, own, enemy, {}, list(commands)]],
    }


class MicroCoverageTests(unittest.TestCase):
    def test_checked_in_drills_and_support_scoring(self):
        arena = arena_module()
        folder = Path(__file__).with_name("combat-practice")
        for name in ("supplement", "parallel", "related", "support"):
            cases = arena.load_scenarios(str(folder / f"{name}.json"))
            self.assertFalse(arena.validate_scenarios(cases))
        (support,) = cases

        def score(tags, elapsed=480, attackers=1):
            nc = {
                "support_tags": {1, 2},
                "support_alive": tags,
                "support_opponents": attackers,
            }
            return arena.evaluate_non_combat_objective(
                support, {"nc": nc}, elapsed, 0, 0
            )

        self.assertFalse(score({1, 2}, elapsed=0)[0])
        self.assertFalse(score({1, 2}, attackers=0)[0])
        self.assertEqual(score({1, 3})[1], 50)
        self.assertTrue(score({1, 2})[0])

    def test_related_practice_adds_only_missing_forms_from_training(self):
        prior = player("a", ["Zealot"], ["Marine"])
        extra = player("a", ["Stalker"], ["Marine"])
        splits = {"a": "train"}
        cases, _ = supplement([prior], splits, [], UNITS)
        self.assertFalse(supplement([extra], splits, cases, UNITS)[0])
        more, _ = supplement([prior, extra], splits, cases, UNITS, related=True)
        self.assertEqual(len(more), 1)
        self.assertTrue(more[0]["evidence"]["related_practice"])
        self.assertNotEqual(more[0]["id"], cases[0]["id"])
        self.assertFalse(
            supplement([extra], {"a": "test"}, cases, UNITS, related=True)[0]
        )

    def test_unarmed_support_is_a_separate_survival_diagnostic(self):
        units = dict(
            UNITS,
            observer=dict(
                PHOENIX, name="Observer", slug="observer", domain=set(), role="support"
            ),
        )
        support = player("a", ["Observer"], ["Marine"])
        normal = player("b", ["Zealot"], ["Marine"])
        splits = {"a": "train", "b": "train"}
        self.assertFalse(supplement([support], splits, [], units)[0])
        cases, _ = supplement([normal, support], splits, [], units, support=True)
        self.assertEqual(len(cases), 1)
        self.assertEqual(cases[0]["evidence"]["objective"], "support_survival")

    def test_no_test_origin_or_impossible_roster_can_drive_a_fixture(self):
        training = player("train", ["Marine", "Zealot"], ["Marine", "Stalker"])
        test = player("test", ["Zealot", "Stalker"], ["Marine"], ["Blink"])
        fixtures, summary = supplement(
            [test, training], {"train": "train", "test": "test"}, [], UNITS
        )
        (case,) = fixtures
        self.assertEqual(case["origin_match_id"], "train")
        self.assertEqual([u[0] for u in case["p1_units"]], ["zealot"])
        self.assertEqual([u[0] for u in case["p2_units"]], ["marine"])
        self.assertNotIn("p1_upgrades", case)
        self.assertEqual(summary["matchups"]["PvT"]["p1"]["observed"], 1)
        self.assertIn("Stalker", summary["pro_contact_roster"])
        self.assertNotIn("Stalker", summary["training_contact_roster"])

    def test_skip_old_roster_and_incompatible_weapons(self):
        existing = [
            {
                "our_race": "Protoss",
                "enemy_race": "Terran",
                "p1_units": [["zealot", 5, 0, 0]],
                "p2_units": [["marine", 2, 0, 0]],
            }
        ]
        same = player("same", ["Zealot"], ["Marine"])
        new = player("air", ["Phoenix"], ["Marine"])
        self.assertEqual(
            supplement([same, new], {"same": "train", "air": "train"}, existing, UNITS)[
                0
            ],
            [],
        )

    def test_use_fresh_origins_and_group_equal_upgrade_conditions(self):
        fixtures, _ = supplement(
            [
                player("a", ["Stalker"], ["Marine"], ["Blink"]),
                player("b", ["Zealot"], ["Marine"]),
                player("c", ["Zealot"], ["Marine"]),
            ],
            {s: "train" for s in "abc"},
            [],
            UNITS,
        )
        self.assertEqual([r["origin_match_id"] for r in fixtures], ["a", "b"])
        self.assertEqual(fixtures[0]["p1_upgrades"], ["Blink"])
        self.assertEqual(list(concurrent(fixtures)), [])
        fixtures[1]["p1_upgrades"] = ["Blink"]
        (group,) = concurrent(fixtures)
        self.assertEqual(group["p1_upgrades"], ["Blink"])
        self.assertEqual(
            [f["source"]["origin_match_id"] for f in group["fights"]], ["a", "b"]
        )

    def test_seeds_a_fresh_roster_even_if_its_types_are_already_covered(self):
        existing = [
            {
                "our_race": "Protoss",
                "enemy_race": "Terran",
                "p1_units": [[unit, 5, 0, 0]],
                "p2_units": [["marine", 2, 0, 0]],
            }
            for unit in ("zealot", "stalker")
        ]
        source = player("fresh", ["Zealot", "Stalker"], ["Marine"])
        (case,), report = supplement([source], {"fresh": "train"}, existing, UNITS)
        self.assertEqual(case["origin_match_id"], "fresh")
        self.assertEqual(case["evidence"]["new_roster_coverage"], [])
        self.assertEqual(report["matchups"]["PvT"]["p1"]["supplemental"], 0)
