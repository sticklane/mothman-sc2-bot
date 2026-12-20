import gzip
import json
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

from line_support import WINDOW, recovery
from mining_restart import (
    checks,
    next_orders,
    probe,
    schedule,
    score,
    slots,
    stage,
    summarize,
)
from observe_workers import BUILD, return_routes
from test_line_support import force


class RestartTests(unittest.TestCase):
    def test_follow_individual_workers_without_calling_missing_samples_idle(self):
        probe_row = {
            "tick": 0,
            "options": [{"worker": w, "spare": w != 4} for w in range(5)],
        }
        orders = {t: {w: 0 for w in range(5)} for t in range(8, 113, 8)}
        del orders[8][1]
        orders[16][2] = 16
        orders[112][3] = 295
        self.assertEqual(
            next_orders(probe_row, orders),
            {"remained_idle": 1, "incomplete": 1, "other_order": 1, "resumed": 1},
        )

    def test_air_staging_requires_uninterrupted_evidence_for_each_mover(self):
        job = {"sha": "abc", "side": 2, "name": "Mothman", "mid": "abc-2", "end": 1800}
        event = {
            "tick": 640,
            "hall": 2**32 + 9,
            "kind": "move",
            "pairs": [["Tempest", 4, 3, 12]],
            "miners": [2**32 + 3, 2**32 + 5],
            "outcome": {"hall_lost": False, "workers": {"idle": 1, "other": 1}},
        }
        events = [
            event,
            dict(event, kind="arrival"),
            dict(event, outcome=None),
            dict(event, outcome={"hall_lost": True, "workers": {"idle": 2}}),
            *[
                dict(
                    event,
                    outcome={"hall_lost": False, "workers": {"idle": 1, state: 1}},
                )
                for state in ("mining_elsewhere", "missing", "lost")
            ],
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "in").mkdir()
            (root / "in/queue.json").write_text(json.dumps([job]))
            (root / "in/abc-2.SC2Replay").write_bytes(b"x")
            path = root / "events.jsonl"
            row = {"job": job, "result": 1, "stop": 1800, "events": events}
            path.write_text(json.dumps(row))
            self.assertEqual(stage(root, root / "check", path), 1)
            (game,) = json.loads((root / "check/in/visits.json").read_text())
            (contact,) = game["contacts"]
            self.assertEqual(game["outcome"], "WIN")
            self.assertEqual(contact["workers"], [3, 5])
            self.assertEqual(contact["attack"], {"Tempest": 1})
            self.assertEqual(contact["hall"], 9)
            row["job"]["side"] = 1
            path.write_text(json.dumps(row))
            with self.assertRaisesRegex(ValueError, "vision queue"):
                stage(root, root / "wrong", path)

    def test_original_miners_only_and_censored_follow_up(self):
        before = force(10, 0)
        before[11][14] = [[298, 501]]
        at = force(10, 0)
        at[11][14] = []
        other = force(10, 0)
        other[11][0] += 2**32
        frames = {0: before, 16: at, 464: at, 688: other, 912: before}
        result = recovery(frames, 16, [11], 900)
        self.assertEqual(result["probes"], {448: {11: "idle"}, 672: {11: "missing"}})
        self.assertIsNone(recovery(frames, 0, [11], 900))
        before[11][14] = []
        self.assertEqual(recovery(frames, 16, [11], 900)["miners"], [])

    def test_no_double_booking_and_reassign_flexible_worker(self):
        jobs = {1: {(8, 10), (9, 11)}, 2: {(8, 10)}, 3: {(8, 10)}}
        self.assertEqual(slots(jobs, {8: [15, 16], 9: [9, 10]}, Counter()), 2)
        self.assertEqual(slots(jobs, {8: [0, 16], 9: [0, 16]}, Counter({10: 1})), 2)
        self.assertEqual(
            slots({w: {(8, 10)} for w in range(25, 50)}, {8: [0, 16]}, Counter()), 2
        )

    def test_count_once_and_require_path_and_clear_patch(self):
        e = {
            "workers": [
                [2**32 + i, 0, 0, order, 0]
                for i, order in enumerate((0, 0, 0, 0, 16, 298))
            ],
            "halls": [[8, 6, 0, 16, 16], [9, 13, 0, 0, 1]],
            "minerals": [[6, 1, 0], [7, 18, 0], [5, 70, 0]],
        }
        with patch(
            "observe_workers.path_distances", return_value=[2, 1, 2, 1, 2, 1, 0, 0]
        ) as rpc:
            routes = return_routes(None, e, {0, 1, 2, 3})
        self.assertEqual(rpc.call_args.args[1][0][2], [2.5, 0])
        f = {"economy": e, "tick": 1, "routes": routes}
        self.assertEqual(len(list(checks({1: f}))), 2)
        blocked = {(1, 2**32 + 1, 18, 0), (1, 2**32 + 2, 1, 0), (1, 2**32 + 2, 18, 0)}
        p = probe(f, set(range(7)), blocked)
        self.assertEqual(
            p["counts"],
            {
                "workers": 7,
                "observed": 6,
                "idle": 4,
                "other": 1,
                "mining": 1,
                "path": 3,
                "clear": 2,
                "cycle": 2,
                "spare": 1,
                "slots": 1,
            },
        )
        self.assertEqual(p["options"][0]["hall"], 9)
        self.assertEqual(next(checks({1: f}))["shuttle"][1], [3.5, 0])
        held = probe(f, {0}, blocked | {(1, 9, 7)})
        self.assertEqual(held["counts"]["clear"], 1)
        self.assertEqual(held["counts"]["slots"], 0)
        self.assertEqual(return_routes(None, dict(e, minerals=[]), {0}), [])

    def test_schedule_short_visit_and_missing_frame(self):
        c = {
            "tick": 16,
            "mining": [],
            "workers": [1, 2],
            "observed_workers": [2, 1],
            "lost": [],
            "hall_lost": False,
        }
        g = {
            "mid": 1,
            "sha": "s",
            "side": 1,
            "stop": 688,
            "contacts": [
                c,
                dict(c, lost=[1]),
                dict(c, workers=[3], observed_workers=[]),
            ],
        }
        ticks, plan = schedule(g)
        self.assertEqual(plan, {"464": [1, 2]})
        self.assertTrue(set(range(368, 465, 4)).issubset(ticks))
        self.assertLess(max(ticks), 688)
        data = {"game": dict(g, return_ticks=plan), "build": BUILD, "frames": []}
        with self.assertRaisesRegex(ValueError, "missing return"):
            list(score(g, data, None, None))
        row = {"probes": {WINDOW: {"counts": {"observed": 1, "workers": 2}}}}
        summary = summarize([row])
        self.assertNotIn("full_no_mining", summary[WINDOW])
        self.assertEqual(summary[672], {"short": 1})

    def test_archive_capture_preserves_side_and_prior_orders(self):
        job = {"sha": "abc", "side": 2, "name": "Mothman", "mid": "abc-2", "end": 500}
        visit = {
            "tick": 16,
            "hall": 8,
            "attack": {"Reaper": 3},
            "workers": [1, 2],
            "observed_workers": [1, 2],
            "mining": [],
            "lost": [],
            "hall_lost": False,
        }
        with tempfile.TemporaryDirectory() as root:
            source = Path(root) / "vision"
            work = Path(root) / "return"
            for folder in (source / "in", source / "reviews", source.parent / "sites"):
                folder.mkdir(parents=True)
            (source / "in/abc-2.SC2Replay").write_bytes(b"x")
            with gzip.open(source / "reviews/abc-2.json.gz", "wt") as f:
                json.dump({"job": job, "lines": [visit], "stop": 500}, f)
            with gzip.open(source.parent / "sites/abc.json.gz", "wt") as f:
                json.dump({"result": [2, 1]}, f)
            self.assertEqual(stage(source, work), 1)
            (game,) = json.loads((work / "in/visits.json").read_text())
            (rec,) = json.loads((work / "in/contacts.json").read_text())["games"]
        self.assertEqual(rec["return_ticks"], {"464": [1, 2]})
        self.assertTrue(rec["capture_pairs"] and rec["capture_forces"])
        before = {"tick": 0, "economy": {"workers": [[1, 0, 0, 298], [2, 0, 0, 16]]}}
        after = {
            "tick": 464,
            "routes": [],
            "economy": {
                "tick": 464,
                "workers": [[1, 0, 0, 0, 0], [2, 0, 0, 0, 0]],
                "minerals": [],
                "halls": [],
            },
        }
        data = {"build": BUILD, "game": rec, "frames": [before, after]}
        with patch("mining_restart.screen", return_value=set()):
            (row,) = score(game, data, None, None)
            self.assertEqual(row["outcome"], "WIN")
            totals = summarize([row])[448]
            self.assertEqual((totals["idle"], totals["prior_idle"]), (2, 1))
            after["economy"]["workers"][0][0] += 2**32
            with self.assertRaisesRegex(ValueError, "ambiguous"):
                list(score(game, data, None, None))
