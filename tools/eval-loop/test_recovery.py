import sqlite3
import tempfile
import unittest
from pathlib import Path

from decision_mining import connect
from decision_recovery import (
    HORIZON,
    Recovery,
    evaluate,
    local_losses,
    reactions,
    training_cases,
)
from decision_review import add_recovery
from play_review import encode
from test_decisions import game


def contact(i=1, t=1200, x=20, **kw):
    return {
        "role": "defend",
        "side": 1,
        "seq": i,
        "tick": t,
        "x": x,
        "y": 20,
        "threat": "Zergling",
        **kw,
    }


def example(k, **kw):
    return {
        "sha": str(k),
        "source": "pro",
        "split": "train",
        "baseBuild": 12,
        "year": 2025,
        "site": "expansion",
        "side": 1,
        "seq": 2,
        "x": 20,
        "y": 20,
        "initial": 1,
        "prior": 0,
        "killer": "Roach",
        "matchup": "TvZ",
        "hit": 8400,
        "lost": 0,
        "other": ["field"],
        "distant": ["field"],
        **kw,
    }


class RecoveryTests(unittest.TestCase):
    def test_no_lookahead_and_no_shared_worker(self):
        g = game()
        g["kills"] += [
            [1200, 1, "Probe", 21, 20, "Zergling", False],
            [1201, 1, "Probe", 36, 20, "Roach", False],
            [1200 + HORIZON, 1, "Probe", 21, 20, "Zergling", False],
        ]
        self.assertEqual(sum(map(len, local_losses(g).values())), len(g["kills"]))
        records = [
            contact(),
            contact(2, 1199, 86, role="field"),
            contact(3, 1201, 110, role="raid"),
            contact(4, 1250, 52),
        ]
        a, b = list(reactions(g, records))
        self.assertEqual(
            (a["hit"], a["initial"], a["lost"], a["credited"]), (1200, 2, 1, 0)
        )
        self.assertEqual(a["other"], ["field"])
        self.assertEqual(a["distant"], ["field"])
        self.assertEqual(b["hit"], 1350)
        self.assertEqual(b["other"], ["defend", "field", "raid"])
        g["kills"] = [r for r in g["kills"] if r[0] <= 1200]
        before = next(reactions(g, records))
        self.assertEqual(before, {**a, "lost": 0})

    def test_late_kill_does_not_vote_twice_and_incomplete_is_skipped(self):
        g = game()
        g["kills"] = [
            [t, 1, "Probe", 20, 20, "Roach", False] for t in [1850, 1880, 2110]
        ]
        contacts = [contact(), contact(2, 1872)]
        self.assertEqual([v["lost"] for v in reactions(g, contacts)], [1])
        g["end"] = 1850 + HORIZON - 1
        self.assertEqual(list(reactions(g, contacts)), [])
        g = game()
        g["kills"].append([1200, 1, "Probe", 20, 20, "Marine", False])
        self.assertFalse(list(reactions(g, [contact()])))

    def test_reference_filtering_and_separate_tiers(self):
        r = example(0, lost=4)
        base = [
            example(0),
            example(1),
            example(1, seq=5),
            example(2, lost=2),
            example(3, split="validation"),
            example(4, source="loop"),
            example(5, hit=500),
            example(6, site="main"),
            example(7, killer="Marine"),
            example(8, prior=1),
            example(9, initial=2),
        ]
        self.assertEqual(Recovery(base).compare(r)["level"], "unmatched")
        for kw, level in [
            ({"other": [], "distant": []}, "local"),
            ({"distant": []}, "activity"),
            ({}, "distant"),
        ]:
            m = Recovery(base + [example(10, **kw)])
            a = m.compare(r)
            self.assertEqual(
                (a["level"], a["median"], a["gap"], len(a["refs"])), (level, 0, 4, 3)
            )
            self.assertEqual(a["refs"], m.compare(dict(r, lost=0))["refs"])
        exact = Recovery([example(i) for i in [1, 2, 3]] + [example(4, baseBuild=17)])
        self.assertEqual(len(exact.compare(r)["refs"]), 3)

    def test_practice_requires_three_training_games_with_attribution(self):
        def row(i, **kw):
            return {
                **example(i),
                "source": "loop",
                "outside": True,
                "bot": 1,
                "level": "activity",
                "lost": 4,
                "gap": 3,
                "median": 1,
                "credited": 3,
                "refs": [],
                **kw,
            }

        few = [
            row(1),
            row(1),
            row(2),
            row(3, split="validation"),
            row(4, credited=2),
            row(5, level="local"),
            row(6, outside=False),
            row(7, other=[]),
            row(8, site="fallen"),
        ]
        self.assertFalse(list(training_cases(few)))
        picks = {}
        name = "sc2-def-rd27-tvz-roach-scv-recovery"
        add_recovery(picks, {name: {}}, few + [row(9)])
        self.assertEqual(picks[name]["games"], 3)
        self.assertEqual(picks[name]["parallel"], ["field"])

    def test_cache_rematches_when_a_pro_leaves_training(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            db = connect(out)
            self.addCleanup(db.close)
            for i in range(4):
                sha = str(i)
                (out / (sha + ".js")).write_text(
                    'storeGame("' + sha + '",' + encode(game()) + ")"
                )
                db.execute(
                    "insert into games values(?,'1',?,'train',0,'',8000,'')",
                    (sha, "pro" if i else "loop"),
                )
                db.execute("insert into game_builds values(?,12,2025)", (sha,))
                for s in (1, 2):
                    db.execute(
                        "insert into sides values(?,?,'test','PvZ',1,?)",
                        (sha, s, int(not i and s == 1)),
                    )
                db.execute(
                    "insert into cases values(?,1,1,1200,20,20,'defend','Zergling',1,'{}','{}')",
                    (sha,),
                )
            rows, _ = evaluate(db, out, out)
            self.assertEqual(rows[0]["level"], "activity")
            db.execute("update games set split='validation' where sha='2'")
            self.assertEqual(evaluate(db, out, out)[0][0]["level"], "unmatched")
            db.execute("delete from games where sha='0'")
            self.assertEqual(evaluate(db, out, out)[0], [])
            with sqlite3.connect(out / "recovery.sqlite") as cache:
                self.assertEqual(
                    cache.execute("select count(*) from scores").fetchone()[0], 0
                )
