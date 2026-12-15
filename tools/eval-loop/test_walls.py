import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from decision_mining import connect
from decision_walls import CUTOFF, compare, publish, spacing


def opening():
    return {
        "end": CUTOFF,
        "bases": {"1": ["T", 20, 20], "2": ["Z", 120, 120]},
        "upgrades": [],
        "buildings": [
            [0, 1, "CommandCenter", 20, 20, 0, None, 1],
            [0, 2, "Hatchery", 120, 120, 0, None, 2],
            [360, 1, "SupplyDepot", 30, 30, 860, None, 3],
            [620, 2, "SpawningPool", 115, 120, 1390, None, 4],
            [920, 1, "Barracks", 32, 30, 1920, None, 5],
            [2410, 1, "SupplyDepot", 35, 31, None, None, 6],
            [2600, 2, "Hatchery", 105, 107, None, None, 7],
        ],
    }


class Walls(unittest.TestCase):
    def test_half_tile_and_chain(self):
        g = opening()
        r = spacing(g, 1)
        self.assertEqual((r["tick"], r["gap"], r["opening"]), (2410, 0, "Early pool"))
        self.assertEqual(r["points"][1][:2], [32.5, 30.5])
        g["buildings"][5][3] += 1
        self.assertEqual(spacing(g, 1)["gap"], 1)
        g["buildings"][5][3:5] = [30, 32]
        self.assertEqual(spacing(g, 1)["gap"], 0)
        g["buildings"][5][3:5] = [32, 30]
        self.assertEqual(spacing(g, 1)["status"], "Conflicting footprints")

    def test_timing_and_unusable_replays(self):
        g = opening()
        g["buildings"][3][0] = 2500
        self.assertEqual(spacing(g, 1)["opening"], "Unknown")
        g["buildings"][6][0] = 1150
        self.assertEqual(spacing(g, 1)["opening"], "Hatch first")
        g["upgrades"] = [[2411, 1, "Barracks → BarracksFlying"]]
        self.assertEqual(spacing(g, 1)["gap"], 0)
        g["upgrades"][0][0] = 2409
        self.assertEqual(spacing(g, 1)["status"], "Lost or lifted")
        g["upgrades"] = []
        g["buildings"][2][6] = 2410
        self.assertEqual(spacing(g, 1)["status"], "Lost or lifted")
        g["buildings"][5][0] = CUTOFF + 1
        self.assertEqual(spacing(g, 1)["status"], "Missing start")
        g["end"] = CUTOFF - 1
        self.assertEqual(spacing(g, 1)["status"], "Short replay")

    def test_distinct_training_references_only(self):
        row = dict(
            spacing(opening(), 1),
            match="TvZ",
            sha="ours",
            source="loop",
            split="validation",
            baseBuild=1,
            side=1,
            year=2026,
        )
        pro = dict(row, sha="a", source="pro", split="train")
        rows = [
            row,
            pro,
            dict(pro, side=2),
            dict(pro, sha="b"),
            dict(pro, sha="c", remote=True),
            dict(pro, sha="d", split="validation"),
            dict(pro, sha="e", opening="Pool first"),
        ]
        compare(rows)
        self.assertNotIn("median", row)
        compare(rows + [dict(pro, sha="f", gap=2), dict(pro, sha="g", baseBuild=2)])
        self.assertEqual(row["median"], 0)
        self.assertEqual(row["refs"], [["a", 1], ["b", 1], ["f", 1]])

    def test_refresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            db = connect(out)
            self.addCleanup(db.close)
            for sha in ("a", "b", "c", "ours"):
                src = "loop" if sha == "ours" else "pro"
                db.execute(
                    "insert into games values(?, 'stamp', ?, 'train', 0, 'map', 5000, '')",
                    (sha, src),
                )
                db.execute("insert into game_builds values(?, 1, 2025)", (sha,))
                db.executemany(
                    "insert into sides values(?,?,?,?,?,?)",
                    [
                        (sha, 1, "</script>", "TvZ", 1, int(src == "loop")),
                        (sha, 2, "other", "ZvT", 2, 0),
                    ],
                )
            with patch("decision_walls.load", return_value=opening()) as loader:
                publish(db, out, out)
                self.assertEqual(loader.call_count, 4)
                self.assertNotIn('"</script>"', (out / "walls.html").read_text())
                self.assertEqual(
                    next(
                        r
                        for r in json.loads((out / "walls.json").read_text())
                        if r["sha"] == "ours"
                    )["median"],
                    0,
                )
                db.execute("update games set split='validation' where sha='b'")
                rows = publish(db, out, out)
                self.assertNotIn("median", next(r for r in rows if r["sha"] == "ours"))
                self.assertEqual(loader.call_count, 4)
