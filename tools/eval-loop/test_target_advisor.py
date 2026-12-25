import json
import unittest
from collections import Counter
from importlib.util import find_spec
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from target_advisor import (
    assess,
    contrast,
    evidence,
    fit,
    predict,
    recommend,
    summarize,
    truth,
)
from target_context import context, previous, pro_rows

WEAPONS = {"stalker": (6, 6), "zealot": (1, 0)}


def orders(click=4, late=80):
    data = {
        "units": {
            "1": [1, 0, "Stalker", 0, 0, None, []],
            "2": [1, 0, "Stalker", 0, 0, None, []],
            "3": [2, 0, "Marine", 10, 0, None, []],
            "4": [2, 0, "SiegeTankSieged", 15, 0, None, []],
            "5": [2, 0, "Pylon", 11, 0, None, []],
            "6": [2, 0, "Barracks", 10, 0, None, []],
            "7": [2, 300, "Nexus", 8, 0, None, []],
            "8": [2, 0, "Marine", 6, 0, 248, []],
        },
        "positions": [
            [240, 1, 0, 0],
            [240, 2, 0, 1],
            [240, 3, 10, 0],
            [240, 4, 15, 0],
            [240, 8, 6, 0],
            [480, 3, late, 1],
        ],
    }
    actions = [
        (244, 1, [1, 2], "blink", None, (12, 0)),
        (252, 1, [1, 2], "target", click, None),
        (260, 1, [1, 2], "target", 3, None),
    ]
    return [
        dict(r, split="train", replay="pro")
        for r in pro_rows(data, actions, 1, "PvT", WEAPONS, Counter())
    ]


class TargetAdvisorTest(unittest.TestCase):
    def test_only_prior_observations(self):
        a, b = orders(), orders(3, 4)
        self.assertEqual(a[0]["size"], 2)
        self.assertEqual(a[0]["previous"], "blink")
        self.assertIsNone(a[0]["prior_target"])
        self.assertEqual(a[1]["prior_target"], "siegetanksieged")
        self.assertEqual(b[1]["prior_target"], "marine")
        self.assertNotEqual(a[0].pop("choice"), b[0].pop("choice"))
        self.assertEqual(a[0], b[0])
        opts = {n: (d, s, c) for n, d, s, c in a[0]["options"]}
        self.assertEqual(set(opts), {"marine", "siegetanksieged", "pylon"})
        self.assertEqual(opts["marine"][1:], (2, 1))
        self.assertEqual(opts["siegetanksieged"], (7.0, 1, 1))
        self.assertEqual(
            previous([1, 2], {1: (4, "target", 5), 2: (4, "target", 4)}, 10),
            ("mixed", None),
        )
        self.assertEqual(previous([1], {1: (10, "move", None)}, 10), ("unknown", None))

    def test_support_is_per_individual_and_excludes_air(self):
        actors = [("zealot", 0, 0), ("zealot", 4, 0)]
        options = context(
            actors, [("medivac", 1, 0), ("marine", 0, 0), ("marine", 4, 0)], WEAPONS
        )
        self.assertEqual(options, [["marine", 0.0, 1, 2]])
        self.assertEqual(
            context(actors, [("marine", 2, 0)], WEAPONS), [["marine", 2.0, 2, 1]]
        )

    def test_missing_and_single_alternatives(self):
        rows = orders()
        rows.extend(
            [
                dict(rows[0], choice="banshee"),
                dict(rows[0], choice="point"),
                dict(rows[0], options=[["siegetanksieged", 7.0, 1, 1]]),
            ]
        )
        for r in rows:
            for k in ("types", "geometry", "history"):
                r[k] = {
                    "direct": 0.6,
                    "target": {"marine": 0.2, "pylon": 0.1, "siegetanksieged": 0.7},
                }
        m = summarize(rows)
        self.assertEqual(
            [
                m[k]
                for k in ("attacks", "direct", "represented", "ranked", "ranked_games")
            ],
            [5, 4, 3, 2, 1],
        )
        self.assertEqual(m["history"]["correct"], 1)
        self.assertEqual(m["history"]["first_per_game"], 1)
        self.assertEqual(truth(rows[2]), -1)
        rows[0]["options"] = [["siegetanksieged", 9.0, 0, 1], ["marine", 4.0, 1, 1]]
        self.assertEqual(recommend(rows[0], "history", immediate=True), "marine")
        with self.assertRaisesRegex(ValueError, "training replay"):
            assess([dict(rows[0], split="validation")], {"train_games": ["pro"]})

    def test_pro_evidence_includes_point_orders_and_empty_splits(self):
        row = orders()[0]
        types = ["marine", "siegetanksieged"]
        source = [
            row,
            dict(row, choice="point"),
            dict(row, options=[]),
            dict(row, matchup="PvP"),
        ]
        train, valid = evidence(source, [row], types)
        self.assertEqual(train["choices"], {"siegetanksieged": 1, "point": 1})
        self.assertEqual(train["games"], 1)
        self.assertEqual(valid["choices"], {})
        self.assertEqual(valid["games"], 0)

    def test_mismatched_pair_kept_out_of_trade_delta(self):
        with TemporaryDirectory() as folder:
            p = Path(folder) / "arena.json"
            p.write_text(json.dumps({"scenarios": [{"id": "test", "duel_seed": 4}]}))
            inputs = {
                arm: {"path": str(p), "bot": arm, "trade": value}
                for arm, value in [("base", 10), ("trial", 15)]
            }

            def pair():
                return contrast(inputs, [], ["base", "trial"], ["marine", "pylon"])[
                    "pairs"
                ][0]

            with patch("league_practice.comparable", return_value="different starts"):
                self.assertNotIn("trade_change", pair())
            with patch("league_practice.comparable", return_value="paired"):
                self.assertEqual(pair()["trade_change"], 5)
            del inputs["trial"]
            self.assertEqual(pair()["status"], "missing arm")

    @unittest.skipUnless(find_spec("torch"), "training environment only")
    def test_padding_order_and_label_invariance(self):
        rows = orders()
        model = json.loads(json.dumps(fit(rows, True, True)))
        a = rows[0]
        b = dict(a, options=list(reversed(a["options"])), choice="point")
        x, y, z = predict(model, [a, b, dict(a, options=[a["options"][0]])])
        self.assertAlmostEqual(x["direct"], y["direct"])
        for k, v in x["target"].items():
            self.assertAlmostEqual(v, y["target"][k], places=6)
        self.assertEqual(list(z["target"].values()), [1.0])
        with self.assertRaisesRegex(ValueError, "training"):
            fit([dict(a, split="drill")], True)
