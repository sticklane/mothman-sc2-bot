import json
import unittest
from contextlib import contextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch

from maxout_value import STOP, comparison_rows, load_case, lobby, replay_value
from native_opening import sha256


def unit(kind, tick, index, name=None, *, side=1, recycle=1, **fields):
    event = {
        "_event": f"tracker.SUnit{kind}Event",
        "_gameloop": tick,
        "m_unitTagIndex": index,
        "m_unitTagRecycle": recycle,
    }
    if name is not None:
        event.update(m_unitTypeName=name.encode(), m_controlPlayerId=side)
    return event | fields


def resource_stats(tick=STOP):
    fields = (
        "Current",
        "UsedCurrentTechnology",
        "UsedInProgressArmy",
        "UsedInProgressEconomy",
        "UsedInProgressTechnology",
    )
    return {
        "_event": "tracker.SPlayerStatsEvent",
        "_gameloop": tick,
        "m_playerId": 1,
        "m_stats": {
            f"m_scoreValue{resource}{field}": amount
            for field in fields
            for resource, amount in (("Minerals", 50), ("Vespene", 25))
        },
    }


class ReplayValueTest(unittest.TestCase):
    def parse_events(self, *events):
        def parse(path, on_tracker_event):
            for event in events:
                on_tracker_event(event)
            return {"build": 75689, "end": STOP}

        return patch("maxout_value.parse", side_effect=parse)

    def test_counts_completed_living_units_through_death_warp_in_and_recycling(self):
        with self.parse_events(
            unit("Born", 0, 1, "Drone"),
            unit("Born", 10, 2, "Drone"),
            unit("Born", 15, 3, "Queen"),
            unit("Born", 18, 4, "Zergling"),
            unit("Died", 21, 4),
            unit("Born", 24, 4, "Zergling", recycle=2),
            unit("Born", 25, 10, "Stalker", m_creatorAbilityName=b"Hallucination"),
            unit("Born", 27, 9, "Overlord"),
            unit("Init", 30, 5, "Stalker"),
            unit("Done", 32, 5),
            unit("TypeChange", 33, 4, "ZerglingBurrowed", recycle=2),
            unit("Init", 36, 6, "Stalker"),
            unit("Born", 37, 8, "Queen", side=2),
            resource_stats(),
            unit("Done", STOP + 1, 6),
        ):
            _, result = replay_value(Path("game.SC2Replay"), 1, STOP)

        self.assertEqual(
            result["field"], {"Queen": 1, "Stalker": 1, "ZerglingBurrowed": 1}
        )
        self.assertEqual(result["field_value"], 350)
        self.assertEqual(result["first_mobile_ground_defender"]["loop"], 15)
        self.assertEqual(result["first_mobile_ground_defender"]["unit"], "Queen")
        self.assertEqual(result["workers_completed"], 1)
        self.assertEqual(result["workers_alive"], 2)
        self.assertEqual(result["in_progress"]["army"], {"minerals": 50, "vespene": 25})

    def test_requires_exact_resource_snapshot(self):
        with (
            self.parse_events(resource_stats(STOP - 1)),
            self.assertRaisesRegex(ValueError, "exact-loop"),
        ):
            replay_value(Path("game.SC2Replay"), 1, STOP)


class EvidenceTest(unittest.TestCase):
    release = "a" * 64
    trial = "b" * 64
    map_hash = "c" * 64

    def setUp(self):
        workspace = TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        self.case = self.root / "prior" / "Z-v-T-789"
        self.case.mkdir(parents=True)
        self.comparison = {
            "experiment": "difficulty-1 computer contested diagnostic",
            "case": {"id": "Z-v-T"},
            "seed": 789,
            "map": "Map.SC2Map",
            "map_sha256": self.map_hash,
            "matching_start": True,
            "starts": {"baseline": [0, 1], "candidate": [0, 1]},
        }
        (self.case / "comparison.json").write_text(json.dumps(self.comparison))
        for source, digest in (("baseline", self.release), ("candidate", self.trial)):
            replay = self.case / f"{source}.SC2Replay"
            replay.write_text(source)
            trace = {
                "host": {
                    "race": "Zerg",
                    "opponent": "Terran",
                    "player_id": 1,
                    "loop_limit": STOP,
                    "end_tick": STOP,
                    "difficulty": 1,
                    "seed": 789,
                },
                "start": [0, 1],
                "replay_sha256": sha256(replay),
                "binary_sha256": digest,
                "map_sha256": self.map_hash,
            }
            (self.case / f"{source}.json").write_text(json.dumps(trace))

    def test_checks_binary_and_replay_before_reading_tracker(self):
        with self.assertRaisesRegex(ValueError, "trace binary"):
            load_case(self.case, self.comparison, "candidate", self.release)
        (self.case / "candidate.SC2Replay").write_text("wrong replay")
        with self.assertRaisesRegex(ValueError, "replay digest"):
            load_case(self.case, self.comparison, "candidate", self.trial)

    def test_rejects_wrong_actual_lobby_map_and_difficulty(self):
        slots = [
            {
                "m_control": 2,
                "m_teamId": 0,
                "m_difficulty": 3,
                "m_aiBuild": 0,
                "m_handicap": 100,
            },
            {
                "m_control": 3,
                "m_teamId": 1,
                "m_difficulty": 1,
                "m_aiBuild": 1,
                "m_handicap": 100,
            },
        ]
        room = {"m_slots": slots, "m_randomSeed": 1234, "m_isSinglePlayer": True}
        state = {
            "m_lobbyState": room,
            "m_gameDescription": {"m_mapFileName": b"Map.SC2Map"},
        }

        @contextmanager
        def stream(path):
            protocol = Mock()
            protocol.decode_replay_initdata.return_value = {"m_syncLobbyState": state}
            yield Mock(), None, protocol

        host = {"player_id": 1, "difficulty": 1, "seed": 789}
        replay = self.case / "baseline.SC2Replay"
        with patch("maxout_value._streams", stream):
            self.assertEqual(lobby(replay, "Map.SC2Map", host)[1], 1234)
            with self.assertRaisesRegex(ValueError, "replay map"):
                lobby(replay, "Wrong.SC2Map", host)
            with self.assertRaisesRegex(ValueError, "difficulty"):
                lobby(replay, "Map.SC2Map", dict(host, difficulty=2))
            room["m_isSinglePlayer"] = False
            with self.assertRaisesRegex(ValueError, "lobby seed"):
                lobby(replay, "Map.SC2Map", host)

    def test_multiarm_cohort_and_matched_controls(self):
        arms = [
            ("release", self.case.parent, "baseline", self.release),
            ("previous", self.case.parent, "candidate", self.trial),
            ("trial", self.case.parent, "candidate", self.trial),
        ]
        controls = {"seed": 789, "map_sha256": self.map_hash, "lobby": [True, 1234]}
        with patch(
            "maxout_value.load_case", return_value=(controls, {"field_value": 150})
        ):
            (row,) = comparison_rows(arms, cases=["Z-v-T"], expected_count=1)
            self.assertEqual(set(row["arms"]), {"release", "previous", "trial"})
            with self.assertRaisesRegex(ValueError, "expected 2 cases"):
                comparison_rows(arms, expected_count=2)
        for key, bad in (("lobby", [True, 9]), ("seed", 888), ("map_sha256", "d" * 64)):
            with self.subTest(key=key):
                outputs = [(controls, {}), (controls | {key: bad}, {})]
                with (
                    patch("maxout_value.load_case", side_effect=outputs),
                    self.assertRaisesRegex(
                        ValueError, "mismatched controls|cohorts differ"
                    ),
                ):
                    comparison_rows(arms[:2])

    def test_rejects_incomplete_pair(self):
        (self.case / "baseline.SC2Replay").unlink()
        arms = [
            ("release", self.case.parent, "baseline", self.release),
            ("trial", self.case.parent, "candidate", self.trial),
        ]
        with self.assertRaisesRegex(ValueError, "missing a trace or replay"):
            comparison_rows(arms)


if __name__ == "__main__":
    unittest.main()
