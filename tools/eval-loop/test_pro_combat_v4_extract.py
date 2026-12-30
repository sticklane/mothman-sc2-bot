"""Unit tests for Wave W12 pro-combat-v4 threat-stratified K_ENEMIES and ground hazards."""

from __future__ import annotations

import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_combat_extract as ex
import pro_combat_schema as schema


class TestProCombatV4Extract(unittest.TestCase):
    def test_v4_schema_constants_backward_compatible(self) -> None:
        self.assertEqual(schema.SCHEMA_VERSION, 2)
        self.assertEqual(schema.SCHEMA_VERSION_V3, 3)
        self.assertEqual(schema.SCHEMA_VERSION_V4, 4)
        self.assertEqual(schema.ACTOR_FEAT_DIM, 42)
        self.assertEqual(schema.ACTOR_FEAT_DIM_V4, 50)
        self.assertEqual(schema.ACTOR_HAZARD_COLS_V4, (42, 43, 44, 45, 46, 47, 48, 49))
        self.assertEqual(schema.FUSION_IN_DIM, 242)
        self.assertEqual(schema.FUSION_IN_DIM_V4, 250)
        for uid in (4, 32, 50, 57, 75, 79, 111, 114, 496, 499, 503, 694, 734):
            self.assertIn(uid, schema.HIGH_THREAT_CASTER_SIEGE_CAPITAL_IDS)

    def test_threat_stratified_k_enemies_12_lings_2_ht_2_lurkers(self) -> None:
        actor = ex.UnitState(1, 1, 48, 30.0, 30.0, 100, 100, None, False)  # Marine
        enemies: list[ex.UnitState] = []
        # 12 frontline Zerglings at 2.0..6.4t (would crowd out all 8 slots in pure nearest!)
        for i in range(12):
            enemies.append(ex.UnitState(100 + i, 2, 105, 32.0 + 0.4 * i, 30.0, 100, 100, None, False))
        # 2 backline High Templar (75) at 10.0..10.5t + 2 burrowed Lurkers (503) at 11.0..11.5t
        enemies.append(ex.UnitState(201, 2, 75, 40.0, 30.0, 100, 100, None, False))
        enemies.append(ex.UnitState(202, 2, 75, 40.5, 30.0, 100, 100, None, False))
        enemies.append(ex.UnitState(203, 2, 503, 41.0, 30.0, 100, 100, None, False))
        enemies.append(ex.UnitState(204, 2, 503, 41.5, 30.0, 100, 100, None, False))

        # Pure v3 nearest-8 hides ALL High Templar & Lurkers behind the 12 Zerglings!
        res_v3 = ex.build_combat_features(
            actor, "TvZ", "T", [actor], enemies, [(10.0, 10.0)], (80.0, 80.0),
            1, [0, 0, 0], 10, set(), None, schema_version=3,
        )
        assert res_v3 is not None
        uids_v3 = [schema.UNIT_IDS[int(k)] for k in res_v3[1]]
        self.assertEqual(uids_v3, [105] * 8)

        # Threat-stratified v4 MUST surface BOTH High Templar AND Lurkers alongside 4 nearest Lings!
        diag: Counter[str] = Counter()
        res_v4 = ex.build_combat_features(
            actor, "TvZ", "T", [actor], enemies, [(10.0, 10.0)], (80.0, 80.0),
            1, [0, 0, 0], 10, set(), None, schema_version=4, now_tick=100, diag_counts=diag,
        )
        assert res_v4 is not None
        af4, ek4, em4, ef4, _, _, _, _, tags4 = res_v4
        self.assertEqual(af4.shape, (50,))
        self.assertEqual(ef4.shape, (8, 18))
        self.assertEqual(int(em4.sum()), 8)
        uids_v4 = [schema.UNIT_IDS[int(k)] for k in ek4]
        self.assertEqual(uids_v4[0], 105)  # Slot 0 stays global nearest enemy
        self.assertEqual(tags4[0], 100)
        self.assertEqual(uids_v4.count(105), 4)
        self.assertEqual(uids_v4.count(75), 2)
        self.assertEqual(uids_v4.count(503), 2)
        self.assertEqual(diag["backline_threat_promoted"], 1)
        # Distances monotonic across slots 0..7
        dists = ef4[:, 2].tolist()
        self.assertEqual(dists, sorted(dists))

        # Verify 4 distinct high-threat archetypes behind 12 Zerglings all get promoted (Pass B1!)
        enemies_diverse = list(enemies[:12]) + [
            ex.UnitState(301, 2, 75, 40.0, 30.0, 100, 100, None, False),   # HighTemplar
            ex.UnitState(302, 2, 503, 41.0, 30.0, 100, 100, None, False),  # LurkerMPBurrowed
            ex.UnitState(303, 2, 503, 41.2, 30.0, 100, 100, None, False),  # 2nd Lurker
            ex.UnitState(304, 2, 499, 42.0, 30.0, 100, 100, None, False),  # Viper
            ex.UnitState(305, 2, 111, 42.5, 30.0, 100, 100, None, False),  # Infestor
        ]
        res_div = ex.build_combat_features(
            actor, "TvZ", "T", [actor], enemies_diverse, [(10.0, 10.0)], (80.0, 80.0),
            1, [0, 0, 0], 10, set(), None, schema_version=4, now_tick=100,
        )
        assert res_div is not None
        uids_div = {schema.UNIT_IDS[int(k)] for k in res_div[1]}
        self.assertTrue({105, 75, 503, 499, 111}.issubset(uids_div))

        # When <= 8 enemies exist, v4 slots are bit-identical to pure nearest!
        small = enemies[:5] + [enemies[12]]
        s_v4, prom = schema.select_enemy_slots_v4([((e.x - 30.0) ** 2, e.tag, e) for e in small])
        self.assertFalse(prom)
        self.assertEqual([x[1] for x in s_v4], [e.tag for e in small])

    def test_ground_hazard_features_categories_air_immunity_and_urgency(self) -> None:
        # Actor at (30, 30) facing +x (ux=1, uy=0)
        # 1. Friendly PsiStorm centered at (30.5, 30.0), r=2.0 -> hits BOTH sides & air!
        storm = schema.ActiveHazard(30.5, 30.0, 2.0, 100, 164, 0, True, False, True, owner_side=1)
        hz_s = schema.compute_hazard_features_v4(30.0, 30.0, 1.0, 0.0, False, 1, 100, [storm])
        self.assertEqual(float(hz_s[0]), 1.0)  # in_hazard_flag
        self.assertAlmostEqual(float(hz_s[1]), 0.5 / 8.0, places=4)
        self.assertAlmostEqual(float(hz_s[2]), 0.0, places=4)
        self.assertAlmostEqual(float(hz_s[3]), -1.5 / 8.0, places=4)  # inside by 1.5t
        self.assertAlmostEqual(float(hz_s[4]), 1.0, places=4)  # fresh DoT urgency=1.0
        self.assertEqual(tuple(hz_s[5:8].tolist()), (1.0, 0.0, 0.0))

        # 2. CorrosiveBile delayed burst at (32.0, 30.0), r=1.5: urgency ramps UP toward detonation!
        bile = schema.ActiveHazard(32.0, 30.0, 1.5, 200, 256, 1, True, False, True, owner_side=2)
        hz_b_early = schema.compute_hazard_features_v4(30.0, 30.0, 1.0, 0.0, False, 1, 208, [bile])
        hz_b_late = schema.compute_hazard_features_v4(30.0, 30.0, 1.0, 0.0, False, 1, 252, [bile])
        self.assertEqual(float(hz_b_early[0]), 0.0)  # 0.5t outside edge
        self.assertAlmostEqual(float(hz_b_early[3]), 0.5 / 8.0, places=4)
        self.assertGreater(float(hz_b_late[4]), float(hz_b_early[4]))
        self.assertEqual(tuple(hz_b_late[5:8].tolist()), (0.0, 1.0, 0.0))

        # 3. Ground-only enemy LiberatorAG (cat=0) & StasisTrap (cat=2): air actor MUST see all zeros!
        lib_ag = schema.ActiveHazard(30.0, 30.0, 5.0, 100, 324, 0, False, False, False, owner_side=2)
        stasis = schema.ActiveHazard(31.0, 30.0, 4.0, 100, 400, 2, False, False, False, owner_side=2, fixed_urgency=0.80)
        hz_air = schema.compute_hazard_features_v4(30.0, 30.0, 1.0, 0.0, True, 1, 120, [lib_ag, stasis])
        self.assertTrue(np.allclose(hz_air, 0.0))
        # Own enemy-only hazard ignored by same-side actor
        hz_own = schema.compute_hazard_features_v4(30.0, 30.0, 1.0, 0.0, False, 2, 120, [lib_ag, stasis])
        self.assertTrue(np.allclose(hz_own, 0.0))
        # Enemy ground actor inside StasisTrap sees cat=2 (zone_cc)
        hz_cc = schema.compute_hazard_features_v4(30.0, 30.0, 1.0, 0.0, False, 1, 120, [stasis])
        self.assertEqual(float(hz_cc[0]), 1.0)
        self.assertAlmostEqual(float(hz_cc[4]), 0.80, places=4)
        self.assertEqual(tuple(hz_cc[5:8].tolist()), (0.0, 0.0, 1.0))

        # 4. Hazard > 8t outside edge -> all zeros
        far = schema.ActiveHazard(45.0, 30.0, 2.0, 100, 200, 0, True, False, True, owner_side=2)
        self.assertTrue(
            np.allclose(schema.compute_hazard_features_v4(30.0, 30.0, 1.0, 0.0, False, 1, 120, [far]), 0.0)
        )

    def test_end_to_end_v4_extract_and_npz_roundtrip(self) -> None:
        # Build-94137 synthetic game:
        # P1 Protoss HT casts PsiStorm at (34, 30) on tick 100; P2 Terran Marine at (34, 30)
        # moves at tick 112 -> MUST see in_hazard_flag=1.0, hazard_is_dot_aoe=1.0!
        # Also P2 has an enemy OracleStasisTrap (732) at (50, 50) and 10 frontline Marines + 2 Ghosts.
        ht = (10 << 18) | 1
        m_hit = (20 << 18) | 1
        tracker = [
            {"_event": "NNet.Replay.Tracker.SPlayerSetupEvent", "_gameloop": 0, "m_userId": 0, "m_playerId": 1},
            {"_event": "NNet.Replay.Tracker.SPlayerSetupEvent", "_gameloop": 0, "m_userId": 1, "m_playerId": 2},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 0, "m_controlPlayerId": 1, "m_unitTagIndex": 1, "m_unitTagRecycle": 1, "m_unitTypeName": b"Nexus", "m_x": 10, "m_y": 10},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 0, "m_controlPlayerId": 2, "m_unitTagIndex": 2, "m_unitTagRecycle": 1, "m_unitTypeName": b"CommandCenter", "m_x": 80, "m_y": 80},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 1, "m_unitTagIndex": 10, "m_unitTagRecycle": 1, "m_unitTypeName": b"HighTemplar", "m_x": 28, "m_y": 30},
            {"_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 2, "m_unitTagIndex": 20, "m_unitTagRecycle": 1, "m_unitTypeName": b"Marine", "m_x": 34, "m_y": 30},
        ]
        # Add 9 more Marines + 2 Ghosts (50) for P2 so P1 HT faces >8 enemies and promotes Ghosts!
        for i in range(9):
            tracker.append({
                "_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 2,
                "m_unitTagIndex": 21 + i, "m_unitTagRecycle": 1, "m_unitTypeName": b"Marine",
                "m_x": 34.0 + 0.2 * i, "m_y": 30.5,
            })
        for j in range(2):
            tracker.append({
                "_event": "NNet.Replay.Tracker.SUnitBornEvent", "_gameloop": 10, "m_controlPlayerId": 2,
                "m_unitTagIndex": 35 + j, "m_unitTagRecycle": 1, "m_unitTypeName": b"Ghost",
                "m_x": 40.0 + 0.3 * j, "m_y": 30.0,
            })
        # Build 94137: Move=(43,0), PsiStorm=(178,0)
        game_events = [
            {"_event": "NNet.Game.SSelectionDeltaEvent", "_gameloop": 90, "_userid": {"m_userId": 0}, "m_controlGroupId": 10, "m_delta": {"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": [ht]}},
            {"_event": "NNet.Game.SCmdEvent", "_gameloop": 100, "_userid": {"m_userId": 0}, "m_cmdFlags": 0, "m_abil": {"m_abilLink": 178, "m_abilCmdIndex": 0}, "m_data": {"TargetPoint": {"x": 34 * 4096, "y": 30 * 4096}}},
            {"_event": "NNet.Game.SSelectionDeltaEvent", "_gameloop": 108, "_userid": {"m_userId": 1}, "m_controlGroupId": 10, "m_delta": {"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": [m_hit]}},
            {"_event": "NNet.Game.SCmdEvent", "_gameloop": 112, "_userid": {"m_userId": 1}, "m_cmdFlags": 0, "m_abil": {"m_abilLink": 43, "m_abilCmdIndex": 0}, "m_data": {"TargetPoint": {"x": 38 * 4096, "y": 30 * 4096}}},
        ]
        rows, _, stats = ex.extract_game_events(tracker, game_events, 94137, 0, schema_version=4)
        by_tick = {r[17]: r for r in rows if r[10] != 0}

        # Tick 100 (HT casting storm): strictly causal -> storm NOT yet active (all hazard cols 0.0),
        # AND both backline Ghosts MUST be promoted into enemy slots!
        r100 = by_tick[100]
        self.assertEqual(r100[3].shape, (50,))
        self.assertTrue(np.allclose(r100[3][42:50], 0.0))
        e_uids_100 = [schema.UNIT_IDS[int(k)] for k in r100[4]]
        self.assertEqual(e_uids_100.count(50), 2)
        self.assertGreaterEqual(int(stats.get("backline_threat_promoted", 0)), 1)

        # Tick 112 (Marine dodging out of Storm at 34,30): MUST see in_hazard_flag=1.0 & dot_aoe=1.0!
        r112 = by_tick[112]
        self.assertEqual(float(r112[3][42]), 1.0)
        self.assertEqual(float(r112[3][47]), 1.0)
        self.assertEqual(float(r112[3][48]), 0.0)
        self.assertEqual(float(r112[3][49]), 0.0)
        self.assertGreater(float(r112[19]), float(r112[15]))  # hazard boost applied to sample_weight

        with tempfile.TemporaryDirectory() as tmp:
            out_p = Path(tmp) / "train_combat_v4.npz"
            summary = ex.save_combat_npz(
                out_p,
                rows,
                ["a" * 64],
                schema_version=4,
                backline_threat_promoted_rows=int(stats.get("backline_threat_promoted", 0)),
            )
            self.assertEqual(summary["schema_version"], 4)
            self.assertEqual(summary["actor_feat_dim"], 50)
            self.assertEqual(summary["enemy_feat_dim"], 18)
            self.assertTrue(summary["finite_check"])
            self.assertGreater(summary["in_hazard_rows"], 0)
            self.assertGreater(summary["hazard_dot_rows"], 0)
            self.assertGreater(summary["backline_threat_promoted_rows"], 0)
            d = np.load(out_p)
            self.assertEqual(d["actor_feats"].shape[1], 50)
            self.assertEqual(d["enemy_feats"].shape[1:], (8, 18))
            self.assertEqual(int(d["schema_version"]), 4)


if __name__ == "__main__":
    unittest.main()
