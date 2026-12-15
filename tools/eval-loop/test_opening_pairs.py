import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from opening_pairs import changes, matches, opening, report


def game(*buildings):
    return {
        "bases": {"1": ["P", 130, 10], "2": ["P", 10, 10]},
        "end": 4300,
        "names": ["Mothman", "Other"],
        "map": "Map",
        "build": 1,
        "born": [],
        "kills": [],
        "buildings": [[t, 2, u, x, y] for t, u, x, y in buildings],
    }


class OpeningTests(unittest.TestCase):
    def test_production_near_midfield(self):
        proxy = opening(
            game(
                (892, "Gateway", 63, 11),
                (960, "Gateway", 63, 15),
                (980, "Gateway", 65, 15),
            )
        )
        home = opening(game((892, "Gateway", 16, 11), (960, "Gateway", 16, 15)))
        self.assertEqual(proxy["opening"], home["opening"])
        self.assertEqual(changes(proxy, home), ["production", "forward"])
        self.assertEqual(proxy["forward"], {"Gateway": 3})
        self.assertEqual(proxy["focus"], [980, 65, 15])

    def test_sideways_and_post_opening(self):
        home = (860, "Gateway", 12, 10)
        front = (860, "Gateway", 85, 10)
        short = dict(game(home), end=70)
        self.assertIsNone(changes(opening(short), opening(game(front))))
        self.assertIsNone(opening(game()))
        self.assertEqual(
            changes(
                opening(game(home)),
                opening(game((855, "Gateway", 13, 64), (3000, *front[1:]))),
            ),
            [],
        )
        self.assertEqual(
            changes(opening(game(home)), opening(game(home, (1980, "Nexus", 24, 24)))),
            ["expanded"],
        )

    def test_zvz(self):
        first = game((410, "SpawningPool", 16, 14), (1800, "Hatchery", 35, 20))
        second = game((1000, "Hatchery", 35, 20), (1800, "SpawningPool", 16, 14))
        for doc in (first, second):
            doc["bases"]["2"][0] = "Z"
        self.assertEqual(changes(opening(first), opening(second)), ["opening"])

    def test_reviewed_only_and_escaped(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture = ["Mothman", "<other>", "Map", 9]
            pair = {"fixture": fixture, "delta": -1}
            for lane in ("screen", "confirm"):
                d = root / "runs" / ("101-" + lane)
                for arm in ("baseline", "candidate"):
                    (d / arm).mkdir(parents=True)
                    (d / arm / "summary.json").write_text('{"matches":[]}')
                (d / "comparison.json").write_text(json.dumps({"pairs": [pair]}))
            with patch(
                "opening_pairs.reviewed_pairs", return_value={"pairs": []}
            ) as review:
                self.assertFalse(list(matches(root)))
                review.assert_called_once()
            (row,) = matches(root)
            self.assertIsNone(row["differences"])
            self.assertIn("without enough evidence", report([row]))
            left = opening(game((800, "Gateway", 60, 10)))
            right = opening(game((800, "Gateway", 15, 10)))
            row.update(
                baseline=dict(left, sha="a"),
                candidate=dict(right, sha="b"),
                differences=changes(left, right),
            )
            html = report([row])
            self.assertIn("1 of 1", html)
            self.assertIn("&lt;other&gt;", html)
            self.assertIn("play/index.html#a:1:576:60:10:field", html)
            self.assertIn("Worse", html)
