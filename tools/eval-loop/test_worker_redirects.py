import hashlib
import json
import tempfile
import unittest
from contextlib import contextmanager, nullcontext
from pathlib import Path
from unittest.mock import Mock, patch

import worker_redirects as wr
from production_commands import Tracker, selected_orders
from test_production_commands import move, select


def point(tick, x, y=0):
    event = move(tick)
    event["m_data"] = {"TargetPoint": {"x": x * 4096, "y": y * 4096}}
    return event


class RedirectTests(unittest.TestCase):
    def setUp(self):
        self.facts = Tracker(2)
        self.group = {1, 2, 3, 4, 5}
        for tag in self.group | {6, 7, 8}:
            self.facts.history[tag].append((0, 2, "Drone"))
        self.contacts = [{"seq": 11, "tick": 448}, {"seq": 12, "tick": 448}]

    def measure(self, *orders, end=2200):
        return wr.measure(orders, self.facts, self.contacts, end)

    def test_drill_includes_small_orders_and_stops_at_capture_end(self):
        orders = [
            (t, {1}, point(t, x)) for t, x in [(1, 0), (61, 31), (65, 33), (80, 12)]
        ]
        with patch.object(
            wr,
            "replay_orders",
            return_value=nullcontext((orders, self.facts, 100, wr.RENDERER_BUILD)),
        ):
            self.assertEqual(
                wr.drill_moves("game", 36, 65),
                [
                    {"tick": 61, "tags": [1], "xy": (31, 0)},
                    {"tick": 65, "tags": [1], "xy": (33, 0)},
                ],
            )

    def test_overlap_and_repeated_redirects(self):
        self.facts.deaths = [(1200, 1), (821, 2)]
        self.facts.death_points[2] = (8, 12)
        events = []
        for tick, x in [(224, 0), (448, 18), (600, 0)]:
            events.extend([select(tick, sorted(self.group)), point(tick, x)])
        data = self.measure(*selected_orders(events, 1, []))
        self.assertEqual(data["groups"]["orders"], 3)
        self.assertEqual(data["redirects"]["selections"], 10)
        self.assertEqual(data["redirects"]["workers"], 5)
        self.assertEqual(data["redirects"]["lost_after_first"], 1)
        self.assertEqual(data["redirects"]["lost"], 2)
        self.assertEqual(data["moves"][0]["contacts"], [11, 12])
        self.assertEqual(
            data["moves"][1]["deaths"], [{"tag": 2, "tick": 821, "xy": (8, 12)}]
        )

    def test_only_owned_real_workers_and_full_tags(self):
        self.facts.illusions.add(6)
        self.facts.history[7].append((20, 1, "Drone"))
        self.facts.history[8].append((21, 2, "Zergling"))
        self.facts.indices[1] = self.facts.indices[9] = 42
        self.facts.history[1].append((330, None, None))
        self.facts.history[9].append((335, 2, "Drone"))
        data = self.measure(
            (250, {1, 2, 3, 4, 6, 7, 8}, point(250, 0)),
            (300, self.group, point(300, 18)),
            (400, {9}, point(400, 36)),
        )
        self.assertEqual(data["groups"]["orders"], 1)
        self.assertEqual(data["redirects"]["workers"], 0)

    def test_small_followup_and_incomplete_intervals(self):
        self.facts.deaths = [(899, 2)]
        data = self.measure(
            (120, self.group, point(120, 0)),
            (210, {1}, point(210, 1)),
            (224, {1, 2}, point(224, 19)),
            (240, self.group, point(240, 40)),
            end=900,
        )
        self.assertEqual(data["groups"]["workers"], 0)
        self.assertEqual(data["redirects"]["workers"], 1)
        self.assertEqual(data["redirects"]["lost"], 0)
        self.assertEqual(data["moves"][0]["redirects"][0]["tags"], [2])
        self.assertEqual(data["incomplete_moves"], 1)

    def test_endpoints_and_control(self):
        data = self.measure(
            (224, self.group, point(224, 0)),
            (449, self.group, point(449, 30)),
            (500, self.group, point(500, 47)),
            (1120, self.group, point(1120, 0)),
            (1121, self.group, point(1121, 35)),
        )
        self.assertEqual(data["groups"]["orders"], 4)
        self.assertEqual(data["groups"]["lost"], 0)
        self.assertEqual(data["redirects"]["orders"], 0)


class StudyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.study = self.root / "contacts.json"
        self.game = {"mid": 123, "side": 2, "sha": hashlib.sha256(b"data").hexdigest()}
        self.study.write_text(json.dumps({"games": [self.game]}))

    def test_missing_digest_and_unknown_build(self):
        def reason():
            return wr.report(self.root, self.root)["excluded"][0]["reason"]

        self.assertIn("missing", reason())
        path = self.root / "replay-review-test/123.SC2Replay"
        path.parent.mkdir()
        path.write_bytes(b"other")
        self.assertIn("digest", reason())

        @contextmanager
        def fake_streams(path):
            yield None, {"m_version": {"m_baseBuild": 99999}}, None

        path.write_bytes(b"data")
        with patch.object(wr, "_streams", fake_streams):
            self.assertIn("99999", reason())

    def test_missing_stream_excluded_from_controls(self):
        path = self.root / "replay-review-test/123.SC2Replay"
        path.parent.mkdir()
        path.write_bytes(b"data")
        header = {
            "m_version": {"m_baseBuild": wr.RENDERER_BUILD},
            "m_elapsedGameLoops": 2000,
        }
        archive = Mock()
        archive.read_file.side_effect = [b"tracker", None]
        with patch.object(wr, "_streams") as stream:
            stream.return_value.__enter__.return_value = (archive, header, None)
            report = wr.report(self.root, self.study)
        self.assertEqual(report["included_games"], 0)
        self.assertEqual(report["groups"]["workers"], 0)
        self.assertIn("stream", report["excluded"][0]["reason"])

    def test_duplicate_replay(self):
        self.study.write_text(
            json.dumps({"games": [self.game, {**self.game, "mid": 124}]})
        )
        with self.assertRaisesRegex(ValueError, "duplicate"):
            wr.report(self.root, self.study)
