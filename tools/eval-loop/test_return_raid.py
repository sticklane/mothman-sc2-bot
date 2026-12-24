import unittest

from return_raid import CASES, LIMIT, SECOND, WAVES, score, waves


class ReturnRaidTest(unittest.TestCase):
    def test_only_second_wave_changes(self):
        original = waves("rest")["front"]
        self.assertEqual(
            sum(w["count"] for w in original if w["tick"] == 144 and w["ally"]), 4
        )
        for key in CASES:
            front = waves(key)["front"]
            self.assertEqual([w for w in front if w["tick"] < SECOND], original)
            self.assertEqual(
                [
                    (w["kind"], w["count"])
                    for w in front
                    if w["tick"] == SECOND and not w["ally"]
                ],
                [(kind, n) for kind, n, _, _ in WAVES.get(key, [])],
            )

    def setUp(self):
        workers = [[i, False, 45, 99, 23, 45] for i in range(7)]
        halls = [
            [i, False, 18, x, 25.5, 1500] for i, x in enumerate((96.5, 67.5, 123.5), 10)
        ]
        army = [[i, False, 48, 46, 132, 45] for i in range(20, 24)]
        self.frames = [
            {
                "tick": 168,
                "units": workers + halls + army,
                "commands": [
                    {"code": 1, "ability": 3666, "tags": list(range(7)), "target": 42}
                ],
            },
            {"tick": 448, "units": halls},
            {"tick": 896, "units": halls},
            {
                "tick": LIMIT,
                "units": workers[2:] + army[:3] + [[33, False, 45, 99, 23, 45]],
            },
        ]
        self.points = [
            {"tick": t, "bases": [{"base": 10, "assigned": 0}]} for t in (448, 896)
        ]
        self.points.append({"tick": LIMIT, "bases": [], "workers": 6})

    def test_losses_replacements_and_lost_base(self):
        game = {
            "kills": [
                (SECOND, 1, "SCV"),
                (SECOND + 4, 1, "SCV"),
                (640, 2, "SCV"),
                (692, 2, "Roach"),
            ]
        }
        row = score(1, game, self.frames, self.points)
        self.assertEqual((row["before"], row["after"]), (1, 1))
        self.assertEqual((row["workers"], row["original_survivors"]), (6, 5))
        self.assertEqual(row["assigned"], {448: 0, 896: 0, LIMIT: None})
        self.assertEqual(row["natural_hp"], 0)
        self.assertEqual(row["still_forward"], 3)
        self.assertIsNone(row["lowest_seen_hatchery_hp"])
        self.assertEqual(row["raiders_lost"], 1)

    def test_missing_census_is_not_an_empty_base(self):
        with self.assertRaisesRegex(ValueError, "missing mining"):
            score(1, {"kills": []}, self.frames, self.points[1:])
        self.points[1]["bases"] = []
        with self.assertRaisesRegex(ValueError, "inconsistent natural"):
            score(1, {"kills": []}, self.frames, self.points)

    def test_worker_census(self):
        self.points[-1]["workers"] = 5
        with self.assertRaisesRegex(ValueError, "worker census"):
            score(1, {"kills": []}, self.frames, self.points)
