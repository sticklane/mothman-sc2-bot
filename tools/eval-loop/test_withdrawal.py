import json
import tempfile
import unittest
from pathlib import Path

from withdrawal import analyze, compare, measures, start_key


def game(revision="a", run=1):
    site = {
        "workers": 12,
        "miners": [[1, 0, 0, 3666]] * 12,
        "positions": [[48, 5, 1]],
        "xy": [0, 0],
        "first_attack_loop": 4,
    }
    samples = [
        {
            "loop": t,
            "local_mining": 6 if 200 <= t < 400 else 0,
            "visible": 0,
            "nearest": None,
            "minerals": t // 4,
        }
        for t in range(0, 561, 4)
    ]
    drill = {
        "schedule": [56, 280],
        "destination": [12, 30],
        "observations": samples,
        "orders": {"attack": 1, "withdraw": 2},
    }
    drill["orders"]["return"] = 1
    return {
        "rev_id": revision,
        "scenario_id": "sc2-def-dual-zvt-return",
        "finished_at": str(run),
        "opponent_mode": "dummy",
        "two_base_valid": True,
        "end_reason": "mineral_defense_complete",
        "two_base_setup": {
            "main": dict(site, attackers=1),
            "natural": dict(site, attackers=3, seed=3, map="Acropolis", start_loop=40),
        },
        "two_base": {
            "main": {"workers_lost": 0},
            "natural": {"workers_lost": 1, "withdrawal": drill},
        },
    }


class WithdrawalTest(unittest.TestCase):
    def test_no_inference_from_fog_or_orders(self):
        row = game()
        scores = measures(row)
        self.assertEqual(scores["local_mining_worker_loops"], 1200)
        self.assertEqual(scores["first_half_mining_loop"], 200)
        self.assertTrue(scores["later_zero_local_mining"])
        self.assertIsNone(scores["cohort_mining_worker_loops"])
        self.assertFalse(scores["all_seen_outside"])
        self.assertFalse(scores["seen_inside_after_return"])
        samples = row["two_base"]["natural"]["withdrawal"]["observations"]
        samples[50].update(visible=3, nearest=16.1)
        samples[90].update(visible=1, nearest=11)
        self.assertTrue(measures(row)["all_seen_outside"])
        self.assertTrue(measures(row)["seen_inside_after_return"])

    def test_reject_missing_samples_and_unconfirmed_return(self):
        row = game()
        drill = row["two_base"]["natural"]["withdrawal"]
        drill["orders"]["return"] = 0
        with self.assertRaises(ValueError):
            start_key(row)
        drill["orders"]["return"] = 1
        drill["observations"].pop(50)
        with self.assertRaises(ValueError):
            start_key(row)

    def test_match_only_same_recorded_start(self):
        for key, value in (
            ("seed", 4),
            ("map", "Other"),
            ("first_attack_loop", 8),
            ("start_loop", 44),
            ("miners", [[1, 2, 0, 3666]] * 12),
        ):
            other = game("b")
            other["two_base_setup"]["natural"][key] = value
            self.assertNotEqual(start_key(game()), start_key(other))

    def test_worker_streams_require_matching_runner_and_map(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = {
                "image": "i",
                "catalog_sha256": "c",
                "runner_sha256": "r",
                "map_sha256": {"Acropolis": "m"},
                "status": "complete",
                "duel_seed": 3,
            }
            for arm in ("a", "b"):
                path = root / arm / "stream"
                path.mkdir(parents=True)
                (path / "scenarios.jsonl").write_text(json.dumps(game(arm)))
                (path.parent / "manifest.json").write_text(json.dumps(manifest))
            self.assertEqual(analyze(root, "a", "b")["overall"]["pairs"], 1)
            manifest["map_sha256"]["Acropolis"] = "other"
            (root / "b/manifest.json").write_text(json.dumps(manifest))
            self.assertEqual(len(analyze(root, "a", "b")["unmatched"]), 2)

    def test_reuse_only_for_control_and_no_selection_on_outcome(self):
        rows = [game(), game("a", 2), game("b"), game("b"), game("unknown")]
        rows[0]["two_base"]["main"]["workers_lost"] = 5
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "stream.jsonl"
            path.write_text("\n".join(map(json.dumps, rows)))
            result = compare([path], "a", "b")
            self.assertEqual(len(result["pairs"]), 1)
            self.assertEqual(result["pairs"][0]["scores"][0]["main_lost"], 5)
            self.assertEqual(len(result["baseline_repeats"]), 1)
            self.assertEqual(len(result["unmatched"]), 1)
            self.assertEqual(len(result["excluded"]), 2)
            with self.assertRaises(ValueError):
                compare([path], "a", "a")
