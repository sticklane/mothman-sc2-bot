import base64
import gzip
import json
import tempfile
import unittest
from pathlib import Path

from growth_practice import check_pair, curriculum
from growth_study import compare, diagnose, nearest, snapshot, windows


def sample(t, w, loss=0):
    return [
        t,
        50,
        60,
        w,
        900,
        200,
        100,
        1800,
        0,
        loss,
        0,
        {"Nexus": 2, "Gateway": 2, "Assimilator": 1},
    ]


def player(n=1, gain=4, **kw):
    return {
        "id": n,
        "side": 1,
        "bot": "P",
        "group": "Rust standard",
        "self": False,
        "mu": "PvT",
        "opening": "expansion",
        "result": "WIN",
        "map": "Test",
        "date": "",
        "year": 2025,
        "patch": "test",
        "p": {"t240": sample(5312, 30), "t300": sample(6656, 30 + gain)},
    } | kw


class Windows(unittest.TestCase):
    def test_only_comparable_complete_windows(self):
        g = player()
        g["p"]["t300"][9] = 2
        key, initial, change = next(windows(g))
        self.assertEqual((key[2], initial["production"], change["growth"]), (4, 2, 6))
        g["p"]["t300"][0] -= 400
        self.assertFalse(list(windows(g)))
        g = player()
        g["p"]["t240"][11]["Nexus"] = 1
        self.assertFalse(list(windows(g)))

    def test_fixed_opening_prior_damage_distinct_games_and_year(self):
        pros = [player(n, 8) for n in range(10, 14)]
        other = [
            player(90, opening="proxy"),
            player(91, mu="PvZ"),
            player(92, year=2026),
            player(93),
        ]
        other[-1]["p"]["t240"][9] = 1
        data = {"bots": [player(), player(2, 11, result="LOSS")], "pros": pros + other}
        rows, _ = compare(data)
        self.assertEqual([1, 0], [r["label"] for r in rows])
        self.assertEqual(rows[0]["reference"], rows[1]["reference"])
        self.assertEqual(rows[0]["year"], 2025)
        self.assertEqual({10, 11, 12, 13}, {a for a, _, _ in rows[0]["reference"]})
        self.assertEqual(
            next(x for x in diagnose(rows) if x["subset"] == "WIN")["slow"], 1
        )
        data["pros"][3]["id"] = 10
        self.assertFalse(compare(data)[0])

    def test_no_future_ranking(self):
        choices = []
        for n in range(14):
            g = player(n, n)
            _, start, d = next(windows(g))
            choices.append((g, start, d))
        self.assertEqual(len(nearest(choices, choices[0][1])), 12)
        initial = nearest(choices, choices[0][1])
        choices[-1][2]["growth"] = -100
        self.assertEqual(initial, nearest(choices, choices[0][1]))

    def test_training_only_practice(self):
        data = {
            "bots": [player(i) for i in range(10)],
            "pros": [player(i, 9) for i in range(4)],
        }
        rows, _ = compare(data)
        from growth_learning import split

        _, held = split(rows)
        for row in held:
            row["gap"]["growth"] = -999
        self.assertNotIn(curriculum(rows)["PvT"]["id"], {r["id"] for r in held})
        with self.assertRaisesRegex(ValueError, "race"):
            check_pair({"race": "Terran"}, {"race": "Zerg"})

    def test_distinct_source_for_second_round(self):
        data = {
            "bots": [player(i) for i in range(6)],
            "pros": [player(i, 9) for i in range(4)],
        }
        rows, _ = compare(data)
        self.assertNotEqual(
            curriculum(rows)["PvT"]["id"], curriculum(rows + rows, 2)["PvT"]["id"]
        )
        self.assertFalse(curriculum(rows, 7))

    def test_pair_checks_settings_and_allows_different_tech_outcomes(self):
        h = dict.fromkeys(
            (
                "race",
                "opponent",
                "map_sha256",
                "seed",
                "difficulty",
                "loop_limit",
                "gas",
                "expand",
                "caps",
            )
        )
        h.update(support_tech={"first_unit": 123}, study={"frames": []})
        self.assertIsNone(check_pair(h, h | {"support_tech": {"first_unit": 300}}))
        with self.assertRaises(ValueError):
            check_pair(h, h | {"wait_for_support": True})

    def test_report_is_data_only(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "r"
            s = base64.b64encode(
                gzip.compress(json.dumps({"at": 42}).encode())
            ).decode()
            p.write_text(f'<script id="packed"> {s} </script>')
            self.assertEqual(snapshot(p), {"at": 42})
            p.write_text("missing")
            with self.assertRaises(ValueError):
                snapshot(p)
