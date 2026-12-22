import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from area_orders import area_orders, attach_tracker, tracker_events
from drill_orders import compare


def unit(tag, x, hp=40, display=1, alliance=1):
    return SimpleNamespace(
        tag=tag,
        unit_type=75,
        alliance=alliance,
        display_type=display,
        radius=0.375,
        pos=SimpleNamespace(x=x, y=10),
        health=hp,
        shield=20,
    )


def observe(game, tick):
    frames = {
        0: [unit(1, 14, 60)],
        4: [
            unit(1, 12.875),
            unit(2, 13.2),
            unit(3, 10, display=2),
            unit(4, 12, alliance=4),
        ],
        8: [unit(1, 13.5), unit(2, 14.5), unit(3, 15)],
        12: [unit(1, 16, 15)],
    }
    return SimpleNamespace(
        observation=SimpleNamespace(raw_data=SimpleNamespace(units=frames[tick]))
    )


class AreaOrders(unittest.TestCase):
    def setUp(self):
        self.game = {"ticks": [0, 4, 8, 12], "start": 0}
        self.cast = {
            "queued": False,
            "ability": 3757,
            "units": [8],
            "target": 0,
            "x": 10,
            "y": 10,
        }
        self.left = [[], [self.cast], [], []]
        self.right = [[], [dict(self.cast, x=11)], [], []]
        self.sent = {
            "4": [dict(self.cast, result=1)],
            "8": [{"ability": 1036, "units": [1], "result": 88}],
        }

    def rows(self, horizon=4):
        return list(
            area_orders(
                self.game, self.left, self.right, self.sent, observe, 3757, 2.5, horizon
            )
        )

    def test_comparison_reads_actual_requests_and_requires_proxy(self):
        game = dict(self.game, name="case", side=1)
        args = ({"games": [game]}, [self.left], [self.right])
        with self.assertRaisesRegex(ValueError, "live proxy"):
            compare(*args, area=(3757, 2.5, 4))
        with (
            tempfile.TemporaryDirectory() as temp,
            patch("drill_orders.observation", side_effect=observe),
        ):
            game.update(proxy_macro=False, path=temp)
            (Path(temp) / "sent.json").write_text(json.dumps({"4": self.sent["4"]}))
            (row,) = compare(*args, area=(3757, 2.5, 4))
            self.assertIsNone(row["area_replay_sha256"])
            (cast,) = row["area_orders"]
            self.assertEqual(cast["points"]["recorded"], [10, 10])
            self.assertEqual(cast["points"]["candidate"], [11, 10])
            self.assertEqual(cast["recorded_result"], 1)
            self.assertEqual(len(cast["units"]), 3)

    def test_hulls_motion_and_health(self):
        (row,) = self.rows()
        self.assertEqual(row["previous_loop"], 0)
        self.assertEqual(row["recorded_result"], 1)
        self.assertEqual([u["tag"] for u in row["units"]], [1, 2, 4])
        actor, extra, enemy = row["units"]
        self.assertEqual(actor["before"]["hp"], 60)
        self.assertTrue(actor["start"]["overlap"]["baseline"])
        self.assertFalse(actor["next"]["overlap"]["baseline"])
        self.assertTrue(actor["next"]["overlap"]["candidate"])
        self.assertFalse(extra["start"]["overlap"]["recorded"])
        self.assertTrue(extra["start"]["overlap"]["candidate"])
        self.assertEqual(enemy["start"]["alliance"], 4)
        self.assertIsNone(enemy["end"])
        self.assertEqual(actor["orders"], [])
        (longer,) = self.rows(8)
        self.assertIsNone(longer["previous_loop"])
        self.assertEqual(longer["units"][0]["orders"], [[8, 1036, 88]])
        self.assertEqual(longer["units"][0]["end"]["hp"], 15)

    def test_cutoff_missing_and_duplicate(self):
        self.game["start"] = 4
        self.right[1] = []
        (row,) = self.rows(12)
        self.assertIsNone(row["end_loop"])
        self.assertIsNone(row["points"]["candidate"])
        self.assertIsNone(row["units"][0]["start"]["overlap"]["candidate"])
        self.left[1].append(self.cast)
        (row,) = self.rows()
        self.assertTrue(row["ambiguous"])
        self.assertEqual(row["counts"]["baseline"], 2)
        with self.assertRaises(ValueError):
            self.rows(0)

    def test_tracker_keeps_removals_and_archon_fates_distinct(self):
        def event(kind, tick, index, recycle=0, **extra):
            return {
                "_event": "tracker.SUnit" + kind + "Event",
                "_gameloop": tick,
                "m_unitTagIndex": index,
                "m_unitTagRecycle": recycle,
                **extra,
            }

        events = [
            event("Init", 4, 10, m_controlPlayerId=1, m_unitTypeName=b"Archon"),
            event("Init", 4, 11, m_controlPlayerId=2, m_unitTypeName=b"Archon"),
            event("Done", 6, 11),
            event("Died", 7, 1, 1, m_killerPlayerId=2),
            event("Died", 8, 1),
            event("Died", 8, 10, m_killerPlayerId=2),
            event("Done", 16, 10),
        ]
        actor = (1 << 32) + 256
        init, removed, killed = tracker_events(
            events, lambda i, r: (i << 8) + r, {actor}, 4, 12, 1
        )
        self.assertTrue(init["archon"])
        self.assertEqual(removed["unit"], actor)
        self.assertIsNone(removed["killer_player"])
        self.assertEqual(killed["tracker_tag"], init["tracker_tag"])
        self.assertEqual(killed["killer_player"], 2)

    def test_missing_or_wrong_replay(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp) / "duel.inputs-test" / "different-1"
            game = {"path": str(folder), "side": 1}
            rows = [{"units": []}]
            self.assertIsNone(attach_tracker(game, rows))
            (Path(temp) / "duel.SC2Replay").write_bytes(b"wrong replay")
            with self.assertRaisesRegex(ValueError, "does not match"):
                attach_tracker(game, rows)
