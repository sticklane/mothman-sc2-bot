import unittest

from fortified_formations import finish_fixture, formations


def capture():
    return {
        "host": {
            "race": "Zerg",
            "player_id": 1,
            "study": {
                "frames": [
                    {
                        "tick": tick,
                        "units": [
                            [21, True, 73, 42.25, 50.5, 150, 0, None],
                            [22, True, 73, 40, 51, 115, 0, None],
                            [10, True, 59, 40, 50, 982, 0, None],
                            [11, True, 59, 60, 50, 2000, 0, None],
                            [31, False, 105, 37.125, 50.5, 35, 4.5, 10],
                            [32, False, 105, 44, 50, 19, 0, 21],
                            [33, False, 105, 46, 50, 35, 0, 10],
                            [34, False, 105, 40, 47, 0, 0, 10],
                        ],
                    }
                    for tick in (3320, 3420)
                ]
            },
        },
        "guest": {"race": "Protoss"},
    }


class FortifiedFormationsTest(unittest.TestCase):
    def test_weak_nexus_keeps_both_armies_and_the_original_record(self):
        full = next(formations(capture(), {}, "patch"))
        finish = finish_fixture(full)
        self.assertEqual(finish["structure_vitals"], [2, 1])
        self.assertEqual(finish["units"], full["units"])
        self.assertNotIn("structure_vitals", full)
        self.assertEqual(full["contact"]["variant"], "fortified")
        self.assertEqual(finish["contact"]["variant"], "finish")

    def test_observed_geometry_and_tags_stay_aligned(self):
        provenance = {"replay_sha256": "test"}
        early, late, *_ = formations(capture(), provenance, "test-patch")
        for fixture, tick in ((early, 3320), (late, 3420)):
            self.assertEqual(
                (fixture["tick"], fixture["side"], fixture["matchup"]), (tick, 1, "ZvP")
            )
            self.assertEqual(fixture["patch"], "test-patch")
            self.assertEqual(fixture["contact"]["anchor"]["tag"], 10)
            self.assertEqual(fixture["contact"]["provenance"], provenance)
            self.assertEqual(
                fixture["units"],
                [
                    [1, 105, -2.875, 0.5],
                    [1, 105, 4, 0],
                    [2, 59, 0, 0],
                    [2, 73, 0, 1],
                    [2, 73, 2.25, 0.5],
                ],
            )
            roster = fixture["contact"]["roster"]
            self.assertEqual(
                [entry["source_tag"] for entry in roster], [31, 32, 10, 22, 21]
            )
            self.assertEqual(roster[2]["observed_health_shield"], 982)
            self.assertEqual(roster[0]["observed_order_target"], 10)
            self.assertEqual(roster[0]["observed_cooldown"], 4.5)

    def test_changes_only_defending_roster(self):
        _, full, *variants = formations(capture(), {}, "patch")
        self.assertEqual(
            {
                item["contact"]["variant"]: [unit[1] for unit in item["units"][3:]]
                for item in variants
            },
            {
                "one-zealot": [73],
                "exposed": [],
                "zealot-stalker": [73, 74],
                "zealot-adept": [73, 311],
                "probe-route": [73, 73, 84],
            },
        )
        for fixture in variants:
            self.assertEqual(fixture["units"][:3], full["units"][:3])
        self.assertEqual(variants[1]["contact"]["omitted_defender_tags"], [22, 21])
        for fixture in variants[2:4]:
            self.assertEqual(fixture["units"][-1][2:], full["units"][-1][2:])
            self.assertEqual(
                fixture["contact"]["roster"][-1], {"replaces_source_tag": 21}
            )
        self.assertEqual(variants[-1]["contact"]["roster"][-1], {})

    def test_requires_a_targeted_defended_nexus(self):
        invalid = capture()
        frame = invalid["host"]["study"]["frames"][0]
        frame["units"] = [unit for unit in frame["units"] if unit[2] != 73]
        with self.assertRaisesRegex(ValueError, "one targeted, defended Nexus"):
            list(formations(invalid, {}, "patch"))
