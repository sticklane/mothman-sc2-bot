import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from practice_research import (
    anchors,
    audit_catalog,
    home_losses,
    read_catalog,
    recovery_example,
    references,
    screen,
)


class PracticeEvidence(unittest.TestCase):
    def test_looks_back_across_the_first_worker_death_and_splits_victims(self):
        kills = [
            [300, 2, "Probe", 0, 0],
            [100, 1, "Marine", 15, 20],
            [400, 2, "Probe", 30, 0],
            [410, 1, "SCV", 99, 3],
        ]
        group = anchors(kills, 2, 12, 25)
        self.assertEqual(group["distant_death"][1][0], 100)
        self.assertEqual(group["own_workers_apart"][1][0], 400)
        self.assertEqual(group["worker_trade_apart"][1][0], 410)
        self.assertNotIn("own_workers_apart", anchors(kills, 1, 12, 25))

    def test_nearby_and_late_losses_do_not_count(self):
        kills = [
            [0, 2, "Drone", 1, 1],
            [180, 1, "SCV", 25, 1],
            [269, 2, "Drone", 26, 1],
        ]
        self.assertEqual(anchors(kills, 2, 12, 25), {})

    def test_both_sides_stay_in_the_denominator_and_keep_the_same_split(self):
        game = dict.fromkeys(["patch", "names", "map", "year"])
        game.update(bases={"1": ["P"], "2": ["Z"]}, kills=[], buildings=[])
        rows = list(screen([("key", "validation", game)], 12, 25))
        self.assertEqual([r["matchup"] for r in rows], ["PvZ", "ZvP"])
        self.assertTrue(
            all(r["split"] == "validation" and not r["witnesses"] for r in rows)
        )

    def test_recovery_requires_future_coverage_and_counts_only_our_workers(self):
        hits = [[1100, 1, "SCV", 0, 0, "Oracle"], [1160, 1, "SCV", 27, 0, "Zealot"]]
        game = {
            "kills": [
                *hits,
                [1120, 1, "Marine", 0, 0, "Oracle"],
                [1140, 2, "Probe", 40, 0, "Marine"],
            ],
            "end": 3175,
        }
        self.assertIsNone(recovery_example(game, 1, hits))
        game["end"] += 1
        example = recovery_example(game, 1, hits)
        self.assertEqual(example["worker_losses"], 2)
        self.assertEqual(example["loops"], [980, 1280])

    def test_excludes_unfinished_lifted_and_destroyed_halls(self):
        game = {
            "buildings": [[0, 1, "CommandCenter", 0, 0, 10, 80, 1]],
            "hall_moves": [[30, 1, 1, None, None], [50, 1, 1, 30, 30]],
            "kills": [
                [t, 1, "SCV", x, x]
                for t, x in [(1, 2), (12, 2), (30, 2), (55, 2), (60, 30), (80, 30)]
            ],
        }
        self.assertEqual([k[0] for k in home_losses(game)], [12, 60])

    def test_nested_sources_and_both_sides_share_a_replay_reference(self):
        rows = [{"sha": "a" * 64}, {"sha": "a" * 64}, {"sha": "b" * 64}]
        catalog = {"other-map": {"fights": [{"source": "a" * 12 + "-t12"}]}}
        self.assertEqual(references(rows, catalog), {"a" * 64: ["other-map"]})

    def test_zero_energy_is_an_explicit_start_and_duplicates_are_rejected(self):
        with TemporaryDirectory() as d:
            path = Path(d) / "cases.json"
            case = {
                "id": "one",
                "allow_macro": True,
                "fights": [{}, {}],
                "max_loops": 1344,
                "p1_energy": 0,
            }
            path.write_text(json.dumps({"scenarios": [case]}))
            counts = audit_catalog(read_catalog([path]))
            self.assertEqual(counts["both_with_energy"], 1)
            self.assertEqual(counts["both_at_least_60s"], 1)
            self.assertEqual(counts["both_at_least_90s"], 0)
            with self.assertRaisesRegex(ValueError, "duplicate"):
                read_catalog([path, path])
