import json
import tempfile
import unittest
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import patch

import test_promotion
import trial_redirects as tr
from production_commands import Tracker
from test_worker_redirects import point


class TrialRedirects(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.arena = Path(temp.name)
        state = self.arena / "eval-loop/runtime/release"
        self.fixture = test_promotion.PromotionTest()
        self.fixture.root = state / "trials"
        self.fixture.c, self.fixture.b = "new", "old"
        test_promotion.write(
            state / "trial.json", {"candidate": "new", "baseline": "old"}
        )

    def test_same_reviewed_pairs_and_no_replacement_on_corrupt_arm(self):
        def edit(a, b):
            b["matches"][1]["timed_out"] = True

        self.fixture.run_batch(name="one", n=3, edit=edit)
        self.fixture.run_batch(name="repeat", n=1)
        self.fixture.run_batch(name="failed", n=6, status=1)

        def fake(game):
            if game["entry"] == "Mothman-Z2" and "/candidate/" in game["replay"]:
                raise ValueError("broken")
            return {
                **game,
                "groups": {"workers": 12},
                "redirects": {"workers": 2, "lost": 1},
                "incomplete_moves": 1,
                "moves": [],
                "end": 500,
            }

        with patch.object(tr, "decode", fake):
            report = tr.report(self.arena)
        self.assertEqual(report["release_pairs"], 2)
        self.assertEqual(
            report["release_excluded"], {"invalid_pairs": 1, "duplicates": 1}
        )
        (error,) = report["decode_excluded"]
        self.assertEqual(error["arm"], "candidate")
        self.assertIn("broken", error["reason"])
        (pair,) = report["pairs"]
        self.assertEqual(
            (pair["run"], pair["fixture"][0], pair["delta"]), ("one", "Mothman-P2", 1)
        )
        self.assertEqual(pair["candidate"]["side"], 1)
        self.assertNotEqual(pair["baseline"]["sha"], pair["candidate"]["sha"])
        for summary in report["totals"].values():
            self.assertEqual(summary["redirects"]["lost"], 1)
            self.assertEqual(summary["groups"]["workers"], 12)
            self.assertEqual(summary["incomplete_moves"], 1)
            self.assertEqual(summary["games"], 1)
        json.dumps(report, allow_nan=False)

    def test_whole_game_and_short_followup(self):
        p = self.arena / "r"
        p.write_bytes(b"bytes")
        game = {"sha": tr.sha(p), "replay": str(p), "side": 1}

        @contextmanager
        def archive(_):
            yield None, {"m_elapsedGameLoops": 3000}, None

        def read(_path, params):
            facts = Tracker(1)
            group = {1, 2, 3, 4, 5}
            for tag in group:
                facts.history[tag].append((0, 1, "SCV"))
            facts.deaths = [(2400, 1)]
            orders = [
                (t, group, point(t, x))
                for t, x in (
                    (0, 0),
                    (1, 35),
                    (1550, 0),
                    (1600, 30),
                    (2910, 50),
                    (3000, 0),
                )
            ]
            return {
                "end": 3000,
                **tr.workers.measure(orders, facts, params["contacts"], 3000),
            }

        with (
            patch.object(tr.workers, "_streams", archive),
            patch.object(tr.workers, "analyze", read),
        ):
            actual = tr.decode(game)
            self.assertEqual(actual["redirects"]["orders"], 2)
            self.assertEqual(actual["redirects"]["workers"], 5)
            self.assertEqual(actual["incomplete_moves"], 2)
            self.assertEqual(actual["moves"][-1]["tick"], 3000)
            self.assertTrue(all("contacts" not in m for m in actual["moves"]))
            with self.assertRaisesRegex(ValueError, "changed"):
                tr.decode(dict(game, sha="wrong"))

    def test_reproduce_trial_prefix_and_fail_if_missing(self):
        self.fixture.run_batch(n=3)
        with patch.object(tr, "decode", side_effect=ValueError("archive")):
            prefix = tr.report(self.arena, "new", "old", first=2)
            self.assertEqual(prefix["release_pairs"], 2)
            self.assertEqual(prefix["pairs"], [])
            self.assertEqual(
                [row["fixture"][-1] for row in prefix["decode_excluded"]], [1, 2]
            )
            self.assertEqual(prefix["totals"]["candidate"]["games"], 0)
            with self.assertRaisesRegex(ValueError, "more pairs"):
                tr.report(self.arena, "new", "old", first=4)
            with self.assertRaisesRegex(ValueError, "more pairs"):
                tr.report(self.arena, "other", "old", first=2)

    def test_common_horizon_uses_earlier_end_and_individual_redirects(self):
        def move(tick, tags, lost):
            return {
                "tick": tick,
                "redirects": [{"tags": tags}],
                "deaths": [{"tag": t, "tick": tick + tr.workers.WINDOW} for t in lost],
            }

        report = tr.common_horizon(
            [
                {
                    "baseline": {
                        "end": tr.workers.WINDOW + 1,
                        "moves": [move(1, [1], [1])],
                    },
                    "candidate": {
                        "end": 3000,
                        "moves": [move(1, [2], [3]), move(2, [2, 3], [2, 3])],
                    },
                }
            ]
        )
        self.assertEqual(report["redirects"]["candidate"]["workers"], 1)
        self.assertEqual(report["redirects"]["candidate"]["lost"], 0)
        self.assertEqual(report["redirects"]["baseline"]["lost_after_first"], 1)
        self.assertEqual(report["candidate_vs_baseline_pairs"]["lost"]["fewer"], 1)

    def test_pin_both_builds(self):
        for kwargs in (
            {"candidate": "a"},
            {"baseline": "b"},
            {"candidate": "a", "baseline": "a"},
            {"jobs": 0},
            {"first": 0},
            {"first": tr.SAMPLE + 1},
        ):
            with self.assertRaises(ValueError):
                tr.report(self.arena, **kwargs)
