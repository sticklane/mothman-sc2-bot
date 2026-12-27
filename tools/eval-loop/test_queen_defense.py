import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import queen_defense as drill


class QueenDefenseTests(unittest.TestCase):
    def test_review_and_partial_trials_never_launch_or_overwrite(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(drill, "run_match") as play,
        ):
            arm = Path(tmp)
            path = arm / "fast" / "trial.json"
            with self.assertRaises(FileNotFoundError):
                drill.trial((arm, "binary"), "fast", arm / drill.MAP, "map", True)
            self.assertFalse(path.parent.exists())
            path.parent.mkdir()
            replay = path.with_suffix(".SC2Replay")
            replay.write_bytes(b"incomplete trial")
            with self.assertRaises(FileNotFoundError):
                drill.trial((arm, "binary"), "fast", arm / drill.MAP, "map", False)
            self.assertEqual(replay.read_bytes(), b"incomplete trial")
            play.assert_not_called()

    def test_receipt_rejects_wave_and_replay_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "trial.json"
            replay = path.with_suffix(".SC2Replay")
            replay.write_bytes(b"replay")
            _, _, waves = drill.setup("split")
            self.assertEqual(
                [(w["tick"], w["kind"]) for w in waves],
                [
                    (6792, drill.TEMPEST),
                    (7784, drill.TEMPEST),
                    (6792, drill.BANSHEE),
                ],
            )
            siege = {"home": drill.HOME, "waves": waves}
            game = {
                "binary_sha256": "binary",
                "study": {"start": 4},
                "replay_path": str(replay),
                "replay_sha256": drill.sha256(replay),
                "siege": siege,
            }
            path.write_text(json.dumps(game))
            self.assertEqual(
                drill.verify(path, {"binary_sha256": "binary"}, siege), game
            )
            with self.assertRaisesRegex(ValueError, "different siege"):
                drill.verify(path, {}, {**siege, "waves": waves[:-1]})
            replay.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "replay hash mismatch"):
                drill.verify(path, {}, siege)

    def test_readiness_and_losses_stay_within_common_tick(self):
        queen = [1, False, drill.QUEEN, 20, 30, 175]
        tempest = [2, True, drill.TEMPEST, 40, 30, 200]
        late_queen = [3, False, drill.QUEEN, 20, 30, 175]
        frames = [
            {"tick": 4, "units": [tempest], "commands": []},
            {
                "tick": 8,
                "units": [queen],
                "commands": [
                    {"ability": drill.TRAIN_QUEEN, "code": 1, "tags": [11]},
                    {"ability": drill.TRAIN_QUEEN, "code": 2, "tags": [12]},
                ],
            },
            {"tick": 12, "units": [queen, tempest], "commands": []},
            {"tick": 16, "units": [queen, late_queen], "commands": []},
        ]
        game = {
            "study": {"frames": frames},
            "stats": {"expansion_complete": 8},
            "siege": {"waves": [{"kind": drill.TEMPEST, "tick": 8}]},
        }
        outcome = {
            "ours": {"losses": {"Drone": 2, "Lair": 1, "Hive": 1}},
            "enemy": {"losses": {"Tempest": 1}},
            "trade": 10,
        }
        result = drill.evidence(game, outcome, 12)
        self.assertEqual(result["accepted_train_queen"], [{"tick": 8, "halls": [11]}])
        self.assertEqual(
            result["queen_ready"],
            [
                {
                    "tag": 1,
                    "tick": 8,
                    "ticks_after_natural": 0,
                    "ticks_before_contact": 4,
                }
            ],
        )
        self.assertEqual(
            result["first_visible_wave_type_at_or_after_arrival"]["tick"], 12
        )
        self.assertEqual(
            result["enemy_credited_losses"],
            {"Drone": 2, "Queen": 0, "Hatchery": 0, "Lair": 1, "Hive": 1},
        )
        self.assertEqual(result["wave_flyer_kills"], {"Tempest": 1})

    def test_air_score_joins_recycled_tags_and_completed_units(self):
        def event(kind, tick, index, recycle, **fields):
            return {
                "_event": f"NNet.Replay.Tracker.SUnit{kind}Event",
                "_gameloop": tick,
                "m_unitTagIndex": index,
                "m_unitTagRecycle": recycle,
                **fields,
            }

        def tag(index, recycle):
            return (index << 18) | recycle

        events = [
            event("Born", 0, 1, 1, m_controlPlayerId=1, m_unitTypeName=b"Hatchery"),
            event("TypeChange", 8, 1, 1, m_unitTypeName=b"Lair"),
            event("Init", 8, 2, 1, m_controlPlayerId=1, m_unitTypeName=b"HydraliskDen"),
            event("Born", 9, 3, 1, m_controlPlayerId=2, m_unitTypeName=b"Tempest"),
            event("Born", 9, 4, 1, m_controlPlayerId=2, m_unitTypeName=b"Tempest"),
            event("Born", 9, 5, 1, m_controlPlayerId=2, m_unitTypeName=b"Tempest"),
            event("Done", 10, 2, 1),
            event("Died", 13, 3, 1, m_killerPlayerId=1),
            event("Born", 14, 3, 2, m_controlPlayerId=1, m_unitTypeName=b"Hydralisk"),
            event("Init", 14, 6, 1, m_controlPlayerId=1, m_unitTypeName=b"Spire"),
            event("Died", 15, 4, 1, m_killerPlayerId=None),
            event("Done", 17, 6, 1),
        ]
        wave = [
            [(1 << 32) | tag(i, 1), True, drill.TEMPEST, 20, 30, 200] for i in (3, 4, 5)
        ]
        game = {
            "player_id": 1,
            "siege": {"waves": [{"kind": drill.TEMPEST, "tick": 8}]},
            "study": {
                "frames": [{"tick": 12, "units": wave}, {"tick": 16, "units": []}]
            },
        }
        completed, deaths, _, _ = drill.air_tracker(events, tag, 1, 16)
        result = drill.air_evidence(game, completed, deaths, 16)
        self.assertEqual(result["readiness"]["Lair"]["first_ready_tick"], 8)
        self.assertEqual(result["readiness"]["HydraliskDen"]["first_ready_tick"], 10)
        self.assertIsNone(result["readiness"]["Spire"]["first_ready_tick"])
        self.assertEqual(result["first_mobile_aa_ready_tick"], 14)
        self.assertEqual(result["mobile_aa_ticks_after_first_air_contact"], 2)
        rows = result["observed_wave_type_flyers"]
        self.assertEqual([row["death_tick"] for row in rows], [13, 15, None])
        self.assertEqual(
            [row["status"] for row in rows],
            ["killed_by_us", "other_death", "out_of_view"],
        )
        self.assertIsNone(result["all_observed_flyers_dead_tick"])
        game["study"]["frames"][0]["units"] = wave[:2]
        result = drill.air_evidence(game, completed, deaths, 16)
        self.assertEqual(result["all_observed_flyers_dead_tick"], 15)

    def test_town_hall_removals_keep_final_form_and_completion_history(self):
        events = []

        def emit(kind, index, recycle=1, **fields):
            events.append(
                {
                    "_event": f"NNet.Replay.Tracker.SUnit{kind}Event",
                    "_gameloop": len(events) * 4,
                    "m_unitTagIndex": index,
                    "m_unitTagRecycle": recycle,
                    **fields,
                }
            )

        emit("Born", 1, m_controlPlayerId=1, m_unitTypeName=b"Hatchery")
        emit("TypeChange", 1, m_unitTypeName=b"Lair")
        emit("Died", 1, m_killerPlayerId=2)
        emit("Init", 1, 2, m_controlPlayerId=1, m_unitTypeName=b"Hatchery")
        emit("Died", 1, 2, m_killerPlayerId=1)
        emit("Init", 2, m_controlPlayerId=1, m_unitTypeName=b"Hatchery")
        emit("Died", 2, m_killerPlayerId=2)
        emit("Init", 3, m_controlPlayerId=1, m_unitTypeName=b"Hatchery")
        emit("Done", 3)
        emit("TypeChange", 3, m_unitTypeName=b"Lair")
        emit("TypeChange", 3, m_unitTypeName=b"Hive")
        emit("Died", 3)
        emit("Born", 4, m_controlPlayerId=1, m_unitTypeName=b"Hatchery")
        emit("Died", 4, m_killerPlayerId=2)

        _, _, _, removals = drill.air_tracker(events, lambda i, r: (i << 18) | r, 1, 48)
        self.assertEqual(
            [
                (r["form"], r["previously_completed"], r["enemy_credited"])
                for r in removals
            ],
            [
                ("Lair", True, True),
                ("Hatchery", False, False),
                ("Hatchery", False, True),
                ("Hive", True, False),
            ],
        )
        self.assertNotEqual(removals[0]["tag"], removals[1]["tag"])

    def test_forward_and_crossfire_waves_keep_matched_clocks_and_positions(self):
        difficulty, limit, forward = drill.setup("forward")
        self.assertEqual((difficulty, limit), (3, 14784))
        self.assertEqual(
            [(w["tick"], w["count"], w["dx"], w["dy"]) for w in forward],
            [(5376, 2, -74, 92), (7784, 2, -33, 5), (9776, 2, -33, 5)],
        )
        difficulty, limit, crossfire = drill.setup("crossfire")
        self.assertEqual((difficulty, limit), (3, 14784))
        self.assertEqual(
            [(w["tick"], w["count"], w["dx"], w["dy"]) for w in crossfire],
            [
                (6792, 2, -33, 5),
                (8480, 1, -33, 5),
                (8480, 1, -8, 4),
                (10760, 1, -33, 5),
                (10760, 1, -8, 4),
            ],
        )
        self.assertTrue(
            all(
                w["kind"] == drill.TEMPEST and not w["ally"]
                for w in forward + crossfire
            )
        )

    def test_income_uses_the_same_sample_loop_and_censors_later_final_totals(self):
        def game(end, collected):
            return {
                "end_tick": end,
                "player_id": 1,
                "score": {"player_id": 1, "collected_minerals": collected},
                "siege": {"waves": [{"tick": 8}, {"tick": 12}, {"tick": 24}]},
            }

        result = drill.paired_income(
            [game(16, 100), game(20, 130)],
            [{4: {"active_workers": 9}, 12: {}, 16: {}}, {8: {}, 12: {}, 20: {}}],
            16,
        )
        self.assertEqual([row["checkpoint_tick"] for row in result], [8, 12, 16])
        self.assertEqual([row["tracker_sample_tick"] for row in result], [None, 12, 12])
        self.assertEqual(result[-1]["collected"]["minerals"]["collected"], [100, None])
