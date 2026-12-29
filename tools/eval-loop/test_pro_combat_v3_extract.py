"""Unit tests for Wave W10 pro-combat-v3 schema expansion and causal extractor."""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_combat_extract as ex
import pro_combat_schema as schema


class TestProCombatV3Extract(unittest.TestCase):
    def test_v3_vocab_and_abilities_backward_compatible(self) -> None:
        self.assertEqual(schema.UNIT_VOCAB_SIZE, 117)
        self.assertEqual(schema.NUM_ABILITIES, 56)
        self.assertEqual(schema.ENEMY_FEAT_DIM, 16)
        self.assertEqual(schema.ENEMY_FEAT_DIM_V3, 18)
        # Verify key #395/#393 unit IDs and abilities are present
        for uid, name in (
            (130, "PlanetaryFortress"),
            (732, "OracleStasisTrap"),
            (25, "SensorTower"),
            (95, "NydusNetwork"),
            (142, "NydusCanal"),
            (58, "Nuke"),
            (137, "CreepTumorBurrowed"),
            (893, "OverlordTransport"),
        ):
            self.assertIn(uid, schema.UNIT_SPEC_BY_ID)
            self.assertEqual(schema.UNIT_SPEC_BY_ID[uid].name, name)
            self.assertGreater(schema.unit_idx(uid), 0)
        for ab_name in (
            "TransportLoad",
            "TransportUnloadAllAt",
            "TransportUnloadSelf",
            "WarpPrismPhasing",
            "BunkerSalvage",
            "InterferenceMatrix",
            "AntiArmorMissile",
            "AutoTurret",
            "TacNukeStrike",
            "HallucinateScout",
            "HallucinateCombat",
            "StasisWard",
            "NexusRecall",
            "BatteryOvercharge",
            "ViperConsume",
        ):
            self.assertIn(ab_name, schema.ABILITY_BY_NAME)

    def test_v3_enemy_18d_causal_coordination_pf_and_transports(self) -> None:
        # Build-94137 stream with Marine, HighTemplar, WarpPrism, PlanetaryFortress, OracleStasisTrap, NydusCanal
        m1 = (10 << 18) | 1
        m2 = (11 << 18) | 1
        ht1 = (12 << 18) | 1
        ht2 = (13 << 18) | 1
        prism = (14 << 18) | 1
        pf = (20 << 18) | 1
        roach = (21 << 18) | 1
        stasis = (22 << 18) | 1

        tracker = [
            {"_event": "NNet.Replay.Tracker.SPlayerSetupEvent", "_gameloop": 0, "m_userId": 0, "m_playerId": 1},
            {"_event": "NNet.Replay.Tracker.SPlayerSetupEvent", "_gameloop": 0, "m_userId": 1, "m_playerId": 2},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 0, "m_controlPlayerId": 1, "m_unitTagIndex": 1, "m_unitTagRecycle": 1, "m_unitTypeName": b"Nexus", "m_x": 10, "m_y": 10},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 0, "m_controlPlayerId": 2, "m_unitTagIndex": 2, "m_unitTagRecycle": 1, "m_unitTypeName": b"CommandCenter", "m_x": 80, "m_y": 80},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 1, "m_unitTagIndex": 10, "m_unitTagRecycle": 1, "m_unitTypeName": b"Stalker", "m_x": 30, "m_y": 30},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 1, "m_unitTagIndex": 11, "m_unitTagRecycle": 1, "m_unitTypeName": b"Stalker", "m_x": 30, "m_y": 31},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 1, "m_unitTagIndex": 12, "m_unitTagRecycle": 1, "m_unitTypeName": b"HighTemplar", "m_x": 29, "m_y": 30},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 1, "m_unitTagIndex": 13, "m_unitTagRecycle": 1, "m_unitTypeName": b"HighTemplar", "m_x": 29, "m_y": 31},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 1, "m_unitTagIndex": 14, "m_unitTagRecycle": 1, "m_unitTypeName": b"WarpPrism", "m_x": 28, "m_y": 30},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 2, "m_unitTagIndex": 20, "m_unitTagRecycle": 1, "m_unitTypeName": b"PlanetaryFortress", "m_x": 36, "m_y": 30},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 2, "m_unitTagIndex": 21, "m_unitTagRecycle": 1, "m_unitTypeName": b"Marine", "m_x": 34, "m_y": 30},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 2, "m_unitTagIndex": 22, "m_unitTagRecycle": 1, "m_unitTypeName": b"OracleStasisTrap", "m_x": 35, "m_y": 31},
        ]
        # Build 94137 (profile 6): Attack=(46,0), PsiStorm=(178,0), WarpPrism Phasing=(235,0)
        game_events = [
            # Select Stalker m1, direct-target Marine (roach var) at tick 100
            {"_event": "NNet.Game.SSelectionDeltaEvent", "_gameloop": 90, "_userid": {"m_userId": 0}, "m_controlGroupId": 10, "m_delta": {"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": [m1]}},
            {"_event": "NNet.Game.SCmdEvent", "_gameloop": 100, "_userid": {"m_userId": 0}, "m_cmdFlags": 0, "m_abil": {"m_abilLink": 46, "m_abilCmdIndex": 0}, "m_data": {"TargetUnit": {"m_tag": roach, "m_snapshotControlPlayerId": 2, "m_snapshotPoint": {"x": 34 * 4096, "y": 30 * 4096}}}},
            # Select Stalker m2 at tick 102, direct-target same Marine at tick 104 -> MUST see slot 16 > 0!
            {"_event": "NNet.Game.SSelectionDeltaEvent", "_gameloop": 102, "_userid": {"m_userId": 0}, "m_controlGroupId": 10, "m_delta": {"m_removeMask": {"ZeroIndices": [0]}, "m_addUnitTags": [m2]}},
            {"_event": "NNet.Game.SCmdEvent", "_gameloop": 104, "_userid": {"m_userId": 0}, "m_cmdFlags": 0, "m_abil": {"m_abilLink": 46, "m_abilCmdIndex": 0}, "m_data": {"TargetUnit": {"m_tag": roach, "m_snapshotControlPlayerId": 2, "m_snapshotPoint": {"x": 34 * 4096, "y": 30 * 4096}}}},
            # Select HT1 at tick 110, cast PsiStorm at (34, 30) at tick 112
            {"_event": "NNet.Game.SSelectionDeltaEvent", "_gameloop": 110, "_userid": {"m_userId": 0}, "m_controlGroupId": 10, "m_delta": {"m_removeMask": {"ZeroIndices": [0]}, "m_addUnitTags": [ht1]}},
            {"_event": "NNet.Game.SCmdEvent", "_gameloop": 112, "_userid": {"m_userId": 0}, "m_cmdFlags": 0, "m_abil": {"m_abilLink": 178, "m_abilCmdIndex": 0}, "m_data": {"TargetPoint": {"x": 34 * 4096, "y": 30 * 4096}}},
            # Select HT2 at tick 120, cast PsiStorm at tick 124 -> MUST see slot 17 == 1.0 on Marine at (34,30)!
            {"_event": "NNet.Game.SSelectionDeltaEvent", "_gameloop": 120, "_userid": {"m_userId": 0}, "m_controlGroupId": 10, "m_delta": {"m_removeMask": {"ZeroIndices": [0]}, "m_addUnitTags": [ht2]}},
            {"_event": "NNet.Game.SCmdEvent", "_gameloop": 124, "_userid": {"m_userId": 0}, "m_cmdFlags": 0, "m_abil": {"m_abilLink": 178, "m_abilCmdIndex": 0}, "m_data": {"TargetPoint": {"x": 35 * 4096, "y": 30 * 4096}}},
            # Select WarpPrism at tick 130, morph Phasing Mode (235, 0) at tick 132
            {"_event": "NNet.Game.SSelectionDeltaEvent", "_gameloop": 130, "_userid": {"m_userId": 0}, "m_controlGroupId": 10, "m_delta": {"m_removeMask": {"ZeroIndices": [0]}, "m_addUnitTags": [prism]}},
            {"_event": "NNet.Game.SCmdEvent", "_gameloop": 132, "_userid": {"m_userId": 0}, "m_cmdFlags": 0, "m_abil": {"m_abilLink": 235, "m_abilCmdIndex": 0}, "m_data": {"None": None}},
            # Player 2 selects PlanetaryFortress (pf) at tick 140 and focuses Stalker m1 at tick 144!
            {"_event": "NNet.Game.SSelectionDeltaEvent", "_gameloop": 140, "_userid": {"m_userId": 1}, "m_controlGroupId": 10, "m_delta": {"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": [pf]}},
            {"_event": "NNet.Game.SCmdEvent", "_gameloop": 144, "_userid": {"m_userId": 1}, "m_cmdFlags": 0, "m_abil": {"m_abilLink": 46, "m_abilCmdIndex": 0}, "m_data": {"TargetUnit": {"m_tag": m1, "m_snapshotControlPlayerId": 1, "m_snapshotPoint": {"x": 30 * 4096, "y": 30 * 4096}}}},
        ]
        _ = stasis
        rows, _, _ = ex.extract_game_events(tracker, game_events, 94137, 0, schema_version=3)
        by_tick = {r[17]: r for r in rows if r[10] != 0}

        # Tick 100 (m1): slot 16 MUST be 0.0 (no prior focus), shape is (8, 18)
        r100 = by_tick[100]
        self.assertEqual(r100[6].shape, (8, 18))
        self.assertEqual(float(r100[6][0, 16]), 0.0)
        # Verify PlanetaryFortress & OracleStasisTrap are visible in enemy slots (nonzero kind_idx!)
        enemy_uids = {schema.UNIT_IDS[int(k)] for k, m in zip(r100[4], r100[5]) if m > 0.5}
        self.assertIn(130, enemy_uids)
        self.assertIn(732, enemy_uids)
        # Stratified sample_weight boosted (> weight) because rare enemies PF + StasisTrap present
        self.assertGreater(float(r100[19]), float(r100[15]))

        # Tick 104 (m2): sees m1's causal focus damage on slot 0 (Marine)!
        r104 = by_tick[104]
        self.assertGreater(float(r104[6][0, 16]), 0.0)
        self.assertEqual(float(r104[6][0, 17]), 0.0)

        # Tick 112 (ht1): before its own storm -> slot 17 == 0.0; Tick 124 (ht2): after ht1's storm -> slot 17 == 1.0!
        self.assertEqual(float(by_tick[112][6][0, 17]), 0.0)
        self.assertEqual(float(by_tick[124][6][0, 17]), 1.0)

        # Tick 132: WarpPrismPhasing ability (idx 34) extracted!
        self.assertEqual(by_tick[132][14], schema.ABILITY_BY_NAME["WarpPrismPhasing"].index)
        # Tick 144: PlanetaryFortress actor direct-target extracted!
        self.assertEqual(schema.UNIT_IDS[int(by_tick[144][1])], 130)

        # Save NPZ roundtrip check
        with tempfile.TemporaryDirectory() as tmp:
            out_p = Path(tmp) / "train_combat_v3.npz"
            summary = ex.save_combat_npz(out_p, rows, ["a" * 64], schema_version=3)
            self.assertEqual(summary["enemy_feat_dim"], 18)
            self.assertEqual(summary["unk_actor_rows"], 0)
            self.assertEqual(summary["unk_enemy_rows"], 0)
            self.assertGreater(summary["planetary_fortress_actor_rows"], 0)
            self.assertGreater(summary["planetary_fortress_enemy_rows"], 0)
            self.assertTrue(summary["finite_check"])
            d = np.load(out_p)
            self.assertEqual(d["enemy_feats"].shape[1:], (8, 18))
            self.assertIn("sample_weight", d)


if __name__ == "__main__":
    unittest.main()
