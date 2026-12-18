"""Offline checks for ladder coverage, worker outcomes and replay evidence."""

import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from curriculum import (
    coverage,
    defense_priorities,
    entry_matchups,
    periods,
    rematches,
    report,
)


def visit(level="context", games=(9,), **changes):
    return {
        "entry": "A",
        "role": "defend",
        "match": "PvT",
        "site": "main",
        "phase": "later",
        "threat": "Marine",
        "build": 75689,
        "parallel": True,
        "level": level,
        "visits": len(games),
        "games": {str(i): [str(i), 2, 4] for i in games},
        "damage": games,
        "wins": [9] if 9 in games else [],
        "sampled": 1,
        "similar": 0,
        "first": {},
        **changes,
    }


class CurriculumTests(unittest.TestCase):
    def test_fixed_ladder_cohort_and_training_only_periods(self):
        history = [
            {
                "split": "train",
                "batch": b,
                "visits": 5,
                "games": 2,
                "novel": 3,
                "unfamiliar": 1,
            }
            for b in ("04", "01", "02")
        ]
        history.append({"split": "validation", "batch": "03"})
        data = {
            "history": history,
            "rows": [],
            "ladder": [
                visit(
                    "detail",
                    first={
                        "01": {"type": 1, "context": 1},
                        "02": {"detail": 1},
                        "04": {"repeat": 1},
                    },
                ),
                visit("missing", parallel=False),
            ],
        }
        curve = [{"source": "loop", "first": 0.2, "final": 0.19}]
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            exposure = "const EXPOSURE=" + json.dumps(data)
            (folder / "exposure.js").write_text(exposure)
            (folder / "review.js").write_text(
                "const REVIEW=" + json.dumps({"risk": {"curve": curve}})
            )
            result = report(folder, 1)
            self.assertEqual(result, report(folder, 1))
            self.assertEqual(
                result["source_sha256"]["exposure.js"],
                hashlib.sha256(exposure.encode()).hexdigest(),
            )
            self.assertEqual(result["local"]["total"]["visits"], 15)
            self.assertEqual(result["local"]["latest"]["novel"], 3)
            self.assertEqual(result["risk_curve"], curve)
            ladder = result["ladder"]
            self.assertEqual(ladder["all"]["games"], 1)
            self.assertEqual(ladder["all"]["visits"], 2)
            self.assertEqual(ladder["all"]["before"]["type"], 1)
            self.assertEqual(ladder["all"]["previous"]["detail"], 1)
            self.assertEqual(ladder["all"]["latest"]["repeat"], 1)
            (only,) = ladder["by_entry_matchup"]
            self.assertEqual(only["games"], 1)
            self.assertEqual(only["busy_defense"]["latest"]["repeat"], 1)
            self.assertEqual(only["isolated_defense"]["total"]["type"], 0)
            self.assertEqual(ladder["by_role"]["defend"]["total"]["detail"], 1)
            self.assertEqual([r["sampled"] for r in ladder["by_role_parallel"]], [1, 1])
            (folder / "exposure.js").write_text(exposure + ";alert(1)")
            with self.assertRaises(ValueError):
                report(folder, 1)

    def test_entry_matchups_keep_build_bot_and_random_race_separate(self):
        windows = periods([{"split": "train", "batch": i} for i in ("a", "b")], 1)
        rows = [
            visit(entry="X", match="TvP", games=(1,)),
            visit(entry="X", build=75690, games=(2,)),
            visit(entry="XC", games=(3,)),
            visit(entry="X", role="raid", games=(4,), first={"a": {"type": 1}}),
            visit(entry="X", parallel=False, games=(4,)),
            visit(entry="X", games=(4, 5), similar=1, first={"b": {"type": 2}}),
        ]
        groups = list(entry_matchups(rows, windows))
        self.assertEqual(groups, list(entry_matchups(reversed(rows), windows)))
        self.assertEqual(
            [(r["build"], r["entry"], r["match"]) for r in groups],
            [
                (75689, "X", "PvT"),
                (75689, "X", "TvP"),
                (75689, "XC", "PvT"),
                (75690, "X", "PvT"),
            ],
        )
        group = groups[0]
        self.assertEqual(group["games"], 2)
        self.assertEqual(group["visits"], 4)
        self.assertEqual(group["total"]["type"], 3)
        self.assertEqual(group["busy_defense"]["previous"]["type"], 0)
        self.assertEqual(group["busy_defense"]["latest"]["type"], 2)
        self.assertEqual(group["busy_defense"]["similar"], 1)
        self.assertEqual(group["isolated_defense"]["visits"], 1)
        self.assertEqual(groups[1]["isolated_defense"]["visits"], 0)

    def test_rank_distinct_damage_games_with_wins_and_omit_detailed_matches(self):
        rows = [
            visit("type", (8, 9)),
            visit("missing"),
            visit("detail", (1, 2, 3)),
            visit("missing", (5,), parallel=False),
            visit("missing", damage=[]),
            visit("missing", (1, 2, 3), role="raid"),
        ]
        top, second = defense_priorities(rows, "index.html")
        self.assertEqual((top["damage_games"], top["wins"]), (2, 1))
        self.assertEqual(
            top["examples"][0],
            {"game": 9, "level": "missing", "win": True, "url": "index.html#9:2:4"},
        )
        self.assertEqual(second["damage_games"], 1)
        self.assertFalse(second["parallel"])
        self.assertEqual(defense_priorities(rows[::-1], "index.html"), [top, second])

    def test_rematches_separate_training_and_validation_and_count_games(self):
        pairs = [
            {"gain": n, "exposures": abs(n), "later": ["game", 1, i]}
            for i, n in enumerate((-1, 0, 2))
        ]
        rows = [
            {"split": "train", "rematches": pairs[:1]},
            {"split": "validation", "rematches": pairs},
        ]
        self.assertEqual(
            rematches(rows, "validation", True),
            {"pairs": 2, "better": 1, "same": 0, "worse": 1, "later_games": 1},
        )
        self.assertEqual(rematches(rows, "validation", False)["same"], 1)
        self.assertEqual(rematches(rows, "train", True)["pairs"], 1)

    def test_invalid_period_and_missing_history(self):
        with self.assertRaises(ValueError):
            periods([], 0)
        empty = periods([], 10)
        self.assertEqual(coverage([], empty)["total"]["repeat"], 0)
        with self.assertRaises(ValueError):
            coverage([visit(first={"unknown": {"type": 1}})], empty)
