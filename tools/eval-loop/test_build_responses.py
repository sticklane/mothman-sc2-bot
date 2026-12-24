import tempfile
import unittest
from pathlib import Path

from build_responses import build_report, construction


class BuildResponsesTest(unittest.TestCase):
    def test_construction_compares_ties_and_repeated_starts(self):
        def row(tick, kind):
            return {"start": tick, "kind": kind}

        left = [
            row(0, "Nexus"),
            row(10, "Gateway"),
            row(10, "Pylon"),
            row(20, "Gateway"),
        ]
        right = [row(15, "Pylon"), row(15, "Gateway"), row(30, "Gateway")]
        result = construction(left, right)
        self.assertTrue(result["same_sequence"])
        self.assertEqual(result["starts_by_kind"]["Gateway"]["loop_deltas"], [5, 10])
        right[2] = row(30, "ShieldBattery")
        change = construction(left, right)
        self.assertFalse(change["same_sequence"])
        self.assertEqual(
            change["first_sequence_change"],
            {"standard": (20, ["Gateway"]), "rush": (30, ["ShieldBattery"])},
        )
        self.assertEqual(change["starts_by_kind"]["Gateway"]["rush"], [15])

    def test_pairing_uses_spawn_seed_and_common_cutoff(self):
        def match(index, rush=False, seed=7):
            return {
                "index": index,
                "bot1": "Mothman-PR" if rush else "Mothman-P",
                "bot2": "defender",
                "map": "Map",
                "random_seed": seed,
                "outcome": "Tie",
                "game_steps": 55 if rush else 100,
                "replay_path": f"/previous/run/match-{index}.SC2Replay",
            }

        def read_replay(path):
            swapped = path.stem in {"match-2", "match-3", "match-6"}
            a, b = [10, 10], [20, 20]
            if swapped:
                a, b = b, a
            return {
                "end": 60 if path.stem == "match-3" else 100,
                "bases": {"1": ["P", *a], "2": ["P", *b]},
                "buildings": [
                    [0, 2, "Nexus", *b, 0, None],
                    [30, 2, "Gateway", *b, 50, 90],
                    [70, 2, "Pylon", *b, 85, None],
                ],
                "born": [
                    [20, 2, "Probe", *b],
                    [34, 1, "Zealot", *a],
                    [35, 2, "Zealot", *b],
                    [48, 2, "Observer", *b],
                    [49, 2, "WarpPrismPhasing", None, None],
                    [85, 2, "Stalker", *b],
                ],
                "kills": [[52, 2, "Probe"]],
                "upgrades": [[0, 2, "SprayProtoss"], [50, 2, "BlinkTech"]],
            }

        with tempfile.TemporaryDirectory() as temp:
            run = Path(temp)
            replays = run / "replays"
            replays.mkdir()
            for index in range(1, 7):
                (replays / f"match-{index}.SC2Replay").touch()
            report = build_report(
                run,
                [
                    match(1),
                    match(2),
                    match(3, rush=True),
                    match(4, rush=True),
                    match(5, seed=8),
                    match(6, rush=True, seed=8),
                    match(7, rush=True, seed=9),
                ],
                read_replay,
            )

        first, second, mismatched = report["pairs"]
        self.assertEqual([first["rush"]["match"], second["rush"]["match"]], [4, 3])
        self.assertTrue(second["spawn_match"])
        self.assertFalse(mismatched["spawn_match"])
        self.assertEqual(second["through_loop"], 55)
        player = second["standard"]["players"]["2"]
        self.assertEqual([item["start"] for item in player["buildings"]], [0, 30])
        self.assertEqual(player["buildings"][1]["complete"], 50)
        self.assertIsNone(player["buildings"][1]["death"])
        self.assertEqual(player["workers"]["born"]["first"], 20)
        self.assertEqual(player["workers"]["enemy_kills"]["first"], 52)
        self.assertEqual(player["army"]["by_kind"]["Zealot"]["loops"], [35])
        self.assertEqual(player["army"]["count"], 1)
        self.assertEqual(player["support_births"]["Observer"]["first"], 48)
        self.assertEqual(player["upgrades"], [{"loop": 50, "kind": "BlinkTech"}])
        self.assertEqual(second["rush"]["players"]["1"]["army"]["first"], 34)
        self.assertEqual(report["unpaired"][0]["reason"], "missing replay")


if __name__ == "__main__":
    unittest.main()
