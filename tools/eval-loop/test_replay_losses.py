import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from replay_losses import inputs, parse_losses, report


class ReplayLosses(unittest.TestCase):
    def test_price_workers_ties_and_completed_hall(self):
        game = {
            "end": 90,
            "names": ["A", "B"],
            "buildings": [
                [0, 2, "Nexus", 0, 0, 0, 11],
                [1, 1, "Hatchery", 0, 0, None, 15],
                [0, 1, "Hatchery", 0, 0, 0, 24],
            ],
            "kills": [
                [9, 1, "Drone", 0, 0, "Marine", False],
                [10, 1, "Zergling", 0, 0, "WidowMineBurrowed", False],
                [11, 1, "Zergling", 0, 0, "WidowMine", False],
                [12, 2, "Probe", 0, 0, "Zergling", False],
                [24, 1, "Hatchery", 0, 0, "SiegeTankSieged", True],
                [25, 1, "Drone", 0, 0, "Hellion", False],
                [26, 1, "Drone", 0, 0, "Hellion", False],
                [27, 1, "Ultralisk", 0, 0, "", False],
                [28, 1, "Drone", 0, 0, "Marine", False],
            ],
        }
        result = report(game, 1, 10, 27)
        self.assertEqual(
            result["leaders"],
            {
                "kills": ["Hellion", "WidowMine"],
                "units": ["Hellion", "WidowMine"],
                "value": ["SiegeTank"],
                "workers": ["Hellion"],
                "early": ["WidowMine"],
                "early_workers": [],
            },
        )
        self.assertEqual(result["sources"]["?"]["units"], 1)
        self.assertNotIn("Marine", result["sources"])
        self.assertEqual(result["sources"]["SiegeTank"]["kills"], 1)
        self.assertEqual(report(game, 1, 24, 24)["leaders"]["kills"], ["SiegeTank"])
        self.assertEqual(report(game, 1)["leaders"]["early_workers"], ["Marine"])
        self.assertEqual(report(game, 2)["leaders"]["workers"], ["Zergling"])
        self.assertEqual(report(game, 2, 24)["leaders"]["units"], [])
        with self.assertRaises(ValueError):
            report(game, 1, 0, 91)

    def test_detonations_are_separate_from_enemy_kills(self):
        def stream(path, *, on_tracker_event):
            for idx, tick, killer, recycle in [
                (1, 15, 1, 3),
                (2, 16, 1, 2),
                (3, 9, 1, 3),
                (4, 18, 2, 3),
            ]:
                unit = {"m_unitTagIndex": idx, "m_unitTagRecycle": 3}
                on_tracker_event(
                    {
                        **unit,
                        "_event": "tracker.SUnitBornEvent",
                        "m_controlPlayerId": 1,
                        "m_unitTypeName": b"Zergling",
                    }
                )
                on_tracker_event(
                    {
                        **unit,
                        "_event": "tracker.SUnitTypeChangeEvent",
                        "m_unitTypeName": b"Baneling",
                    }
                )
                on_tracker_event(
                    {
                        **unit,
                        "_event": "tracker.SUnitDiedEvent",
                        "m_killerUnitTagIndex": idx,
                        "m_killerUnitTagRecycle": recycle,
                        "m_killerPlayerId": killer,
                        "_gameloop": tick,
                    }
                )
            return {"buildings": [], "kills": [], "end": 20, "names": ["A", "B"]}

        with patch("replay_losses.parse", stream):
            game = parse_losses("example")
        row = report(game, 1, 10)
        self.assertEqual(row["baneling_detonations"], {"ticks": [15], "value": 75})
        self.assertEqual(row["sources"], {})
        self.assertEqual(report(game, 2)["baneling_detonations"]["value"], 0)

        self.assertEqual([b["cause"] for b in row["baneling_outcomes"]],
                         ["self", "unknown", "enemy"])

    def test_same_loop_blast_credit_uses_full_source_tag(self):
        def stream(path, *, on_tracker_event):
            for i, rec, name in [(1, 3, b"Baneling"), (1, 4, b"BanelingBurrowed"),
                                 (3, 1, b"Probe"), (4, 1, b"Zealot"), (5, 1, b"Probe")]:
                on_tracker_event(dict(_event="tracker.SUnitBornEvent", m_unitTagIndex=i,
                                      m_unitTagRecycle=rec, m_controlPlayerId=1 if i == 1 else 2,
                                      m_unitTypeName=name))
            for i, rec, source, tick in [(3, 1, 4, 15), (1, 3, 3, 15), (1, 4, 4, 15),
                                         (4, 1, 3, 15), (5, 1, 3, 16)]:
                on_tracker_event(dict(_event="tracker.SUnitDiedEvent", _gameloop=tick,
                                      m_unitTagIndex=i, m_unitTagRecycle=rec,
                                      m_killerUnitTagIndex=1, m_killerUnitTagRecycle=source,
                                      m_killerPlayerId=1))
            return {"buildings": [], "kills": [], "end": 20, "names": ["A", "B"]}

        with patch("replay_losses.parse", stream):
            game = parse_losses("example")
        outcomes = report(game, 1, 15, 15)["baneling_outcomes"]
        self.assertEqual([(b["tag"], b["elapsed"], b["workers"], b["victims"]) for b in outcomes],
                         [("1.3", 0, 0, ["Zealot"]), ("1.4", 0, 1, ["Probe"])])
        self.assertEqual(report(game, 2)["baneling_outcomes"], [])
        self.assertEqual(report(game, 1, 16)["baneling_outcomes"], [])

    def test_match_saved_capture_before_scoring(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "replays" / "case.inputs-1234"
            folder.mkdir(parents=True)
            replay = folder.with_name("case.SC2Replay")
            replay.write_bytes(b"original")
            row = {
                "id": "solo",
                "duel_inputs": folder.name,
                "start_loop": 208,
                "end_loop": 448,
            }
            path = root / "result.json"
            path.write_text(json.dumps({"scenarios": [row]}))
            sha = hashlib.sha256(replay.read_bytes()).hexdigest()
            capture = {"sha": sha, "name": "solo", "start": 208}
            (folder / "contacts.json").write_text(json.dumps({"games": [capture]}))
            self.assertEqual(list(inputs(path)), [(replay, "solo", 208, 448)])
            self.assertEqual(list(inputs(replay)), [(replay, None, 0, None)])
            replay.write_bytes(b"replacement")
            with self.assertRaisesRegex(ValueError, "mismatch"):
                list(inputs(path))
