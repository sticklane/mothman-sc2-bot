import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import pro


class ProComparisonTest(unittest.TestCase):
    def test_ordered_matchup_and_checkpoint_survival(self):
        def side(matchup, duration, workers, army):
            checkpoint = {"workers": workers, "army_value": army}
            return {
                "matchup": matchup,
                "duration_sec": duration,
                "checkpoints": {"m6": checkpoint, "m8": checkpoint},
            }

        sides = [
            side("PvT", 600, 40, 1000),
            side("PvT", 1200, 60, 3000),
            side("PvT", 400, 50, None),
            side("PvT", 300, 100, 10000),
            side("TvP", 600, 100, 10000),
        ]
        snapshots = {
            6: {"workers": 46, "army_value": 2500},
            8: {"workers": 56, "army_value": -250},
        }
        with tempfile.TemporaryDirectory() as directory:
            reference = Path(directory) / "reference.jsonl"
            reference.write_text("\n".join(map(json.dumps, sides)), encoding="utf-8")
            with patch.object(pro, "_checkpoints", return_value=("PvT", snapshots)):
                rows = pro.compare_replay("test.SC2Replay", reference)

        self.assertEqual(
            [(row["minute"], row["metric"], row["n"]) for row in rows],
            [(6, "workers", 3), (6, "army_value", 2), (8, "workers", 2)],
        )
        self.assertEqual(
            rows[0],
            {
                "metric": "workers",
                "minute": 6,
                "value": 46,
                "p25": 45,
                "median": 50,
                "p75": 55,
                "n": 3,
                "matchup": "PvT",
            },
        )
        self.assertEqual(rows[1]["median"], 2000)

    def test_no_comparable_checkpoint(self):
        with patch.object(pro, "_checkpoints", return_value=None):
            self.assertEqual(pro.compare_replay("test.SC2Replay", "missing.jsonl"), [])


if __name__ == "__main__":
    unittest.main()
