import hashlib
import json
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

from maxout_duel import CAPS, macro_book
from maxout_production import tracker
from maxout_targets import _first_losses, load_pro, load_quiet


def tracker_event(kind, tick, index, **fields):
    return {
        "_event": f"NNet.Replay.Tracker.SUnit{kind}Event",
        "_gameloop": tick,
        "m_unitTagIndex": index,
        "m_unitTagRecycle": fields.pop("generation", 1),
        **fields,
    }


class QuietCases(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name)
        self.matrix = self.path / "matrix.json"

    def fixture(self, *, book=None, rush=False):
        profile = "XR" if rush else "X"
        name = f"{profile}-P-v-Z"
        policy = {"expand": True, "gas": True}
        if rush:
            policy["rush_goal"] = True
        case = {
            "id": name,
            "profile": profile,
            "race": "Protoss",
            "opponent": "Zerg",
            "policy": policy,
        }
        if book:
            case["play_book"] = book
        replay = self.path / f"{name}.SC2Replay"
        replay.write_bytes(b"fixture replay")
        final = {"tick": 4, "used": 200, "cap": 200, "enemy": 0}
        report = {
            "case": case,
            "map": "Map.SC2Map",
            "map_sha256": "a" * 64,
            "binary_sha256": "b" * 64,
            "replay_path": str(replay),
            "replay_sha256": hashlib.sha256(replay.read_bytes()).hexdigest(),
            "host": dict(
                mode="host",
                seed=12,
                requested="Protoss",
                race="Protoss",
                opponent_requested="Zerg",
                caps=list(CAPS),
                maxout=True,
                loop_limit=100,
                result="Maxed",
                end_tick=4,
                checkpoints=[{"tick": 0, "used": 12, "cap": 15, "enemy": 0}, final],
                stats={"first_contact": None},
                **policy,
            ),
            "guest": {"mode": "idle", "requested": "Zerg", "actions": 0, "end_tick": 8},
        }
        if book:
            report["host"]["play_book"] = book
        record = dict(
            **case,
            **{k: v for k, v in report.items() if k not in {"case", "host", "guest"}},
            seed=12,
            limit=100,
            result="Maxed",
            end_tick=4,
            final=final,
            first_used_200=4,
        )
        return record, report

    def write(self, pairs):
        for record, report in pairs:
            (self.path / (record["id"] + ".json")).write_text(json.dumps(report))
        self.matrix.write_text(json.dumps([record for record, _ in pairs]))

    @patch(
        "maxout_targets._quiet_replay",
        return_value=(75689, 4, 2, [(0, Counter(Probe=12))], tracker([])[2]),
    )
    def test_book_and_ordinary_pinned_random_are_valid_without_a_fixed_partner(
        self, replay
    ):
        for book in (None, macro_book("Protoss", "Zerg")):
            with self.subTest(book=book):
                record, report = self.fixture(book=book)
                self.write([(record, report)])
                (row,) = load_quiet(self.matrix)
                self.assertEqual(
                    (row["id"], row["matchup"], row["book"]),
                    (record["id"], "PvZ", book),
                )
                self.assertEqual((row["side"], row["build"], row["end"]), (2, 75689, 4))
                self.assertEqual(row["sha"], record["replay_sha256"])
                self.assertEqual(row["path"], record["replay_path"])
        self.assertEqual(replay.call_count, 2)

    @patch("maxout_targets._quiet_replay")
    def test_rush_is_ungraded_and_never_decoded_for_comparison(self, replay):
        self.write([self.fixture(rush=True)])
        self.assertEqual(load_quiet(self.matrix), [])
        replay.assert_not_called()

    @patch("maxout_targets._quiet_replay")
    def test_verifies_idle_guest_and_replay_pin(self, replay):
        record, report = self.fixture()
        report["guest"]["actions"] = 1
        self.write([(record, report)])
        with self.assertRaisesRegex(ValueError, "invalid idle guest report"):
            load_quiet(self.matrix)
        report["guest"]["actions"] = 0
        self.write([(record, report)])
        Path(record["replay_path"]).write_bytes(b"changed replay")
        with self.assertRaisesRegex(ValueError, "replay hash mismatch"):
            load_quiet(self.matrix)
        replay.assert_not_called()


class ProfessionalCases(unittest.TestCase):
    def test_filters_non_matching_sides_and_keeps_two_sides_in_one_replay(self):
        def side(id, *, prefix=True, year=2025):
            return {"side": id, "prefix": prefix, "year": year, "matchup": "PvP"}

        games = [
            {"sha": "training", "split": "train", "sides": [side(1)]},
            {
                "sha": "not_matching",
                "split": "validation",
                "sides": [side(1, prefix=False)],
            },
            {"sha": "old", "split": "validation", "sides": [side(2, year=2024)]},
            {"sha": "both", "split": "validation", "sides": [side(1), side(2)]},
        ]
        with tempfile.TemporaryDirectory() as folder:
            ref = Path(folder) / "reference.json"
            ref.write_text(json.dumps(games))
            with patch(
                "maxout_targets._pro_game", return_value=[{"build": 94137}] * 2
            ) as decode:
                self.assertEqual(load_pro(ref, jobs=1), [{"build": 94137}] * 2)
            decode.assert_called_once_with((games[-1], games[-1]["sides"]))

    def test_first_loss_needs_a_completed_known_roster_unit_and_opponent_credit(self):
        def spawn(index, name, *, owner=1, kind="Born", **extra):
            return tracker_event(
                kind, 0, index, m_controlPlayerId=owner, m_unitTypeName=name, **extra
            )

        def death(index, tick, killer):
            return tracker_event("Died", tick, index, m_killerPlayerId=killer)

        events = [
            spawn(1, b"Drone"),
            spawn(2, b"ForceField"),
            spawn(3, b"Gateway", kind="Init"),
            spawn(4, b"Stalker", m_creatorAbilityName=b"HallucinationStalker"),
            spawn(5, b"Marine", owner=2),
            spawn(6, b"Factory", kind="Init"),
            death(1, 3, None),
            death(2, 4, 2),
            death(3, 5, 2),
            death(4, 6, 2),
            tracker_event("Done", 7, 6),
            death(6, 8, 2),
            death(5, 9, 1),
        ]
        self.assertEqual(_first_losses(events), {1: 8, 2: 9})
