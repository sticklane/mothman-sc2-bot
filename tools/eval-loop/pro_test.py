import hashlib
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
                "base_build": 75689,
                "duration_sec": duration,
                "checkpoints": {"m6": checkpoint, "m8": checkpoint},
            }

        sides = [
            side("PvT", 600, 40, 1000),
            side("PvT", 1200, 60, 3000),
            side("PvT", 400, 50, None),
            side("PvT", 300, 100, 10000),
            side("TvP", 600, 100, 10000),
            dict(side("PvT", 600, 100, 10000), base_build=93333),
        ]
        snapshots = {
            6: {"workers": 46, "army_value": 2500},
            8: {"workers": 56, "army_value": -250},
        }
        with tempfile.TemporaryDirectory() as directory:
            reference = Path(directory) / "reference.jsonl"
            reference.write_text("\n".join(map(json.dumps, sides)), encoding="utf-8")
            with patch.object(
                pro, "_checkpoints", return_value=("PvT", snapshots, 75689)
            ):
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

    def test_default_checkpoints_require_an_active_replay(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            reference = root / "inputs/reference.jsonl"
            catalog = root / "runtime/play/players.json"
            reference.parent.mkdir()
            catalog.parent.mkdir(parents=True)
            rows = []
            for i in (1, 2, 3):
                replay = root / str(i)
                replay.write_bytes(bytes([i]))
                rows.append(
                    {
                        "matchup": "PvT",
                        "base_build": 93333,
                        "replay_path": str(replay),
                        "duration_sec": 500,
                        "checkpoints": {"m6": {"workers": 40 + i}},
                    }
                )
            reference.write_text("\n".join(map(json.dumps, rows)))
            with (
                patch.object(pro, "DEFAULT_REFERENCE", reference),
                patch.object(
                    pro,
                    "_checkpoints",
                    return_value=("PvT", {6: {"workers": 42}}, 93333),
                ),
            ):
                self.assertEqual(pro.compare_replay("game", reference), [])
                catalog.write_text(
                    json.dumps(
                        {
                            "rows": [
                                {
                                    "year": 2025,
                                    "key": "pro"
                                    + hashlib.sha256(bytes([i])).hexdigest(),
                                }
                                for i in (1, 2)
                            ]
                        }
                    )
                )
                self.assertEqual(pro.compare_replay("game", reference)[0]["n"], 2)


if __name__ == "__main__":
    unittest.main()
