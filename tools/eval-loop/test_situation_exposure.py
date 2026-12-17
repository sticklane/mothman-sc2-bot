"""Exposure describes games, with validation querying only earlier training batches."""

import unittest
from copy import deepcopy

from situation_exposure import summarize


def example(batch, replay, losses=0, **changes):
    row = {
        "batch": batch,
        "replay": replay,
        "entry": "A",
        "enemy": "B",
        "arena": "arena",
        "seed": 3,
        "matchup": "PvZ",
        "split": "train",
        "baseBuild": 1,
        "side": 1,
        "seq": 0,
        "tick": 3600,
        "opening": "early pool",
        "context": {
            "role": "defend",
            "site": "main",
            "threat": "Zergling",
            "parallel": [0, 0, 0],
            "hit": 0,
            "static": [],
            "sample": [{"Zealot": 1}, {"Zergling": 4}],
            "ours": ["Zealot"],
            "theirs": ["Zergling"],
        },
        "outcome": {"worker": [losses, 0]},
        "refs": [],
        "gap": None,
    }
    row.update(changes)
    return row


class ExposureTests(unittest.TestCase):
    def test_same_batch_cannot_teach_itself_and_validation_never_teaches(self):
        report = summarize(
            [
                example(1, "a", split="validation"),
                example(2, "b"),
                example(2, "c"),
                example(3, "d", split="validation"),
                example(4, "e"),
            ]
        )
        history = {(x["split"], x["batch"]): x["novel"] for x in report["history"]}
        self.assertEqual(
            history,
            {
                ("validation", 1): 1,
                ("train", 2): 2,
                ("validation", 3): 0,
                ("train", 4): 0,
            },
        )

    def test_details_and_new_families_differ(self):
        first = example(1, "a")
        changed = example(2, "b")
        changed["context"]["sample"][1]["Zergling"] = 8
        busy = deepcopy(changed)
        busy.update(batch=3, replay="c")
        busy["context"]["parallel"] = [0, 1, 0]
        history = summarize(
            [
                first,
                changed,
                busy,
                example(4, "d", entry="B"),
                example(5, "e", baseBuild=2),
                example(6, "f", tick=12000),
                example(7, "g", opening="hatch first"),
            ]
        )["history"]
        self.assertEqual([r["unfamiliar"] for r in history], [1, 0, 0, 1, 1, 1, 0])
        self.assertTrue(all(r["novel"] == 1 for r in history))

    def test_first_encounter_per_game_and_opponent(self):
        report = summarize(
            [
                example(1, "a", 3, refs=[["x"], ["x"], ["y"]]),
                example(1, "a", 0, seq=1),
                example(2, "b", 5),
                example(3, "c", 1, refs=[["x"], ["y"], ["z"]], gap=0),
                example(4, "d", 8, enemy="D"),
            ]
        )
        (row,) = report["rows"]
        self.assertEqual(
            [row[k] for k in ("visits", "windows", "games", "fixtures", "opponents")],
            [4, 5, 4, 2, 2],
        )
        self.assertEqual([row[k] for k in ("better", "same", "worse")], [1, 0, 0])
        self.assertEqual([row[k] for k in ("pros", "supported", "scored")], [3, 1, 1])

    def test_increasing_raid_kills_is_an_improvement(self):
        rows = [example(1, "a"), example(2, "b")]
        for i, r in enumerate(rows):
            r["context"]["role"] = "raid"
            r["outcome"]["worker"] = [0, i]
        self.assertEqual(summarize(rows)["rows"][0]["better"], 1)
