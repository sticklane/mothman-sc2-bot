import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from parallel_orders import category, measure, scan, summarize
from test_pair_audit import actor


def sample(*xs):
    units = {}
    for i, x in enumerate(xs):
        tag = 2 * i + 1
        units[tag] = actor(tag, x, target=tag + 1)
        units[tag + 1] = actor(tag + 1, x + 1, enemy=True)
    return units


class OrderTests(unittest.TestCase):
    def test_overlap_starts_after_both_orders_were_seen(self):
        frames = {0: sample(1, 30), 16: sample(1, 33), 32: sample(1, 35)}
        counts, examples = measure(frames, 1, None, {}, {2: 48}, 300)
        self.assertEqual(counts, {"all_2": 2})
        self.assertEqual(examples["all"]["tick"], 16)
        self.assertEqual(examples["all"]["sites"][0]["loss"], "enemy")

    def test_fog_blips_and_nonoverlapping_pairs_do_not_count(self):
        first, second = sample(0, 40), sample(0, 40)
        first[2][10] = 1
        second[4][11] = True
        self.assertEqual(measure({0: first, 16: second}, 1, None, {}, {}, 32), ({}, {}))

    def test_movement_peer_does_not_supply_a_missing_direct_site(self):
        frame = sample(0, 40, 80, 120, 160, 200)
        frame[1][2] = "Marauder"
        frame[3][2] = "Zealot"
        frame[5][2] = "Zergling"

        def recent(mu, row):
            self.assertEqual(mu, "TvP")
            self.assertIn(row["pair"][0], row["our"])
            return (
                {"direct": 1}
                if row["pair"][0] in ("marauder", "zealot")
                else {"movement": 2}
            )

        def older(mu, row):
            return {"direct": 3} if row["pair"][0] == "zergling" else {}

        counts, examples = measure(
            {0: frame}, 2, "TvP", {"recent": recent, "2024": older}, {}, 32
        )
        self.assertEqual(counts["all_5"], 1)
        self.assertEqual(counts["all_6"], 0)
        self.assertEqual(counts["recent_2"], 1)
        self.assertEqual(counts["recent_3"], 0)
        self.assertEqual(counts["either_3"], 1)
        self.assertEqual(counts["either_4"], 0)
        self.assertEqual(examples["either"]["sites"][0]["loss"], "short")

    def test_distinct_replays_views_and_frames(self):
        job = {"mid": "s-1", "sha": "s", "end": 100, "side": 1, "name": "Mothman-P"}
        game = {"players": ["Mothman-P", "Mothman-T"], "result": [2, 1]}
        self.assertEqual(category(job, game), "self")
        game["players"][1] = "MicroDummy"
        self.assertEqual(category(job, game), "dummy")
        game["players"][1] = "Other"
        self.assertEqual(category(job, game), "loss")
        row = {
            "job": job,
            "group": "self",
            "matchup": None,
            "stop": 80,
            "counts": {"all_2": 4},
        }
        total = summarize([row, dict(row, job=dict(job, mid="s-2", side=2))])
        self.assertEqual(total["views"]["self"]["all_2"], 2)
        self.assertEqual(total["games"]["all_2"], 1)
        self.assertEqual(total["frames"]["all_2"], 8)
        self.assertEqual(total["views"]["total"]["truncated"], 2)

    @patch("parallel_orders.reference_keys", return_value=[])
    @patch("parallel_orders.references", return_value={})
    def test_missing_capture_and_retry(self, *_):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            incoming = root / "vision/in"
            incoming.mkdir(parents=True)
            captured = root / "vision/out"
            captured.mkdir()
            (incoming / "queue.json").write_text(
                json.dumps(
                    [{"mid": str(i), "sha": str(i), "side": 1} for i in range(3)]
                )
            )
            (captured / "1.error").touch()
            (captured / "2.json.gz").touch()
            for _ in range(2):
                scan(root, root / "out", 1)
                summary = json.loads((root / "out/progress.json").read_text())
                self.assertEqual(summary["pending"], 1)
                self.assertEqual(summary["capture_errors"], 1)
                self.assertEqual(list(summary["errors"]), ["2"])
                self.assertEqual(summary["unscored"], 0)
