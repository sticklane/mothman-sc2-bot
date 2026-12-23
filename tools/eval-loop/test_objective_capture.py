import unittest
from copy import deepcopy

from objective_capture import extract


def report():
    return {
        "end_tick": 8,
        "study": {
            "start": 4,
            "frames": [
                {"tick": 0},
                {
                    "tick": 4,
                    "digest": "abc",
                    "neutral_tags": "def",
                    "units": [
                        [1, True, 59, 10, 10, 500, 0, None],
                        [2, False, 105, 11, 10, 34, 3, 1],
                        [3, True, 84, 13, 10, 35, 0, 2],
                        [4, False, 105, 9, 10, 35, 1, 1],
                        [5, False, 105, 24, 15, 35, 0, None],
                    ],
                    "queued": [[2, [23, 16]]],
                    "commands": [{"ability": 23, "target": 3, "tags": [2], "code": 1}],
                },
                {
                    "tick": 8,
                    "digest": "b",
                    "neutral_tags": "def",
                    "units": [],
                    "commands": [],
                },
            ],
        },
    }


class ObjectiveCaptureTests(unittest.TestCase):
    def test_preserves_local_observations_and_admissions(self):
        source = report()
        result = extract({"g1": source}, objective_tag=1, start=4, end=8, radius=4)
        self.assertEqual(result["schema_version"], 1)
        self.assertEqual(result["center"], [10, 10])
        frames = result["captures"][0]["frames"]
        self.assertEqual([f["tick"] for f in frames], [4, 8])
        units = {u["tag"]: u for u in frames[0]["units"]}
        self.assertEqual(set(units), {1, 2, 3, 4})
        self.assertEqual(units[1]["health_plus_shields"], 500)
        self.assertEqual(units[2]["observed_first_target"], 1)
        self.assertEqual(units[2]["observed_order_ability"], 23)
        self.assertEqual(units[2]["observed_queued_abilities"], [23, 16])
        self.assertIsNone(units[3]["observed_first_target"])
        self.assertIsNone(units[4]["observed_order_ability"])
        self.assertEqual(
            frames[0]["commands"], source["study"]["frames"][1]["commands"]
        )

    def test_keeps_only_local_retained_attackers_and_matching_hall(self):
        data = report()
        sample = data["study"]["frames"][1]
        sample.update(
            maintained=[2, 3, 100],
            town_halls=[[1, 0.6, 390, 1000, 110, 1000], [99, 1, 500, 500, 0, 0]],
        )
        frames = extract({"a": data}, objective_tag=1, start=4, end=8)["captures"][0][
            "frames"
        ]
        self.assertEqual(frames[0]["maintained"], [2])
        self.assertEqual(frames[0]["town_hall"]["health"], 390)
        self.assertIsNone(frames[1]["town_hall"])

    def test_rejects_missing_or_mismatched_objective(self):
        first = report()
        second = deepcopy(first)
        second["study"]["frames"][1]["units"][0][3] = 11
        with self.assertRaisesRegex(ValueError, "objective moved"):
            extract({"a": first, "b": second}, objective_tag=1, start=4, end=4)
        with self.assertRaisesRegex(ValueError, "no visible enemy objective"):
            extract({"a": first}, objective_tag=7, start=4, end=4)
