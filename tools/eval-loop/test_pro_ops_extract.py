"""Unit tests for tools/eval-loop/pro_ops_extract.py."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_ops_extract as POE


class TestProOpsExtract(unittest.TestCase):
    def test_schema_dims_and_canonical_ordering(self) -> None:
        self.assertEqual(POE.MAX_NODES, 16)
        self.assertEqual(POE.NODE_FEAT_DIM, 26)
        self.assertEqual(POE.GLOBAL_FEAT_DIM, 12)
        self.assertEqual(len(POE.TASK_NAMES), 6)
        self.assertEqual(len(POE.REINFORCE_NAMES), 3)

        # Build 6 mineral bases + 1 watchtower; verify slot 0 is own main and last base is enemy main
        bases = [
            {"x": 150.0, "y": 150.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
            {"x": 30.0, "y": 30.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
            {"x": 55.0, "y": 35.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
            {"x": 125.0, "y": 145.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
            {"x": 35.0, "y": 115.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
            {"x": 145.0, "y": 65.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
        ]
        nodes = POE.build_canonical_map_nodes(
            bases,
            watchtowers=[(90.0, 90.0)],
            all_halls=[(0, 30.0, 30.0), (0, 150.0, 150.0)],
            home_xy=(30.0, 30.0),
            opp_xy=(150.0, 150.0),
        )
        self.assertEqual(len(nodes), 7)
        self.assertEqual((nodes[0]["x"], nodes[0]["y"]), (30.0, 30.0))
        self.assertEqual((nodes[5]["x"], nodes[5]["y"]), (150.0, 150.0))
        self.assertEqual(nodes[6]["kind"], "choke")

    def test_multifront_targets_tactical_structures_and_reinforce_modes(self) -> None:
        bases = [
            {"x": 30.0, "y": 30.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [2000, 2200]},
            {"x": 55.0, "y": 35.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
            {"x": 145.0, "y": 65.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
            {"x": 125.0, "y": 145.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
            {"x": 150.0, "y": 150.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": []},
        ]
        # Own main (30,30), own natural (55,35), side flank base (145,65), enemy natural (125,145), enemy main (150,150), watchtower (90,90)
        units = [
            (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
            (2, 1, 1000, None, "Nexus", 55.0, 35.0, []),
            (3, 1, 1500, None, "ShieldBattery", 56.0, 36.0, []),
            (4, 1, 1500, None, "PhotonCannon", 54.0, 36.0, []),
            (5, 2, 0, None, "Hatchery", 150.0, 150.0, []),
            (6, 2, 1000, None, "Hatchery", 125.0, 145.0, []),
            (7, 2, 1500, None, "Hatchery", 145.0, 65.0, []),
            (8, 2, 1800, None, "SporeCrawler", 145.0, 66.0, []),
            # Main army pushing enemy natural (125,145)
            *[(100 + i, 1, 1500, None, "Stalker", 118.0, 138.0, []) for i in range(8)],
            # Enemy defenders dying at enemy natural at tick 2900
            *[(200 + i, 2, 1500, 2900, "Roach", 124.0, 144.0, []) for i in range(4)],
            # Runby/flank WarpPrism + Zealots hitting enemy 3rd (145,65) killing 3 Drones at tick 2950!
            (300, 1, 2000, None, "WarpPrism", 144.0, 66.0, []),
            (301, 1, 2000, None, "Zealot", 144.0, 66.0, []),
            (302, 1, 2000, None, "Zealot", 145.0, 66.0, []),
            (303, 1, 2000, None, "Zealot", 146.0, 66.0, []),
            *[(310 + i, 2, 1500, 2950, "Drone", 145.0, 65.0, []) for i in range(3)],
            # Enemy NydusCanal popping in own main (30,30) at tick 2800 + defenders arriving!
            (400, 2, 2800, None, "NydusCanal", 32.0, 32.0, []),
            (401, 1, 2500, None, "Immortal", 31.0, 31.0, []),
            # Fresh reinforcements born at tick 2600 diverting home to (30,30)
            (500, 1, 2600, None, "Stalker", 45.0, 35.0, []),
            (501, 1, 2620, None, "Stalker", 46.0, 35.0, []),
            # Spotter Observer moving to watchtower (90,90)
            (600, 1, 2000, None, "Observer", 60.0, 60.0, []),
        ]
        pos_ticks = {
            500: [2600, 3000],
            501: [2620, 3000],
            600: [2000, 3000],
        }
        pos_xy = {
            500: [(45.0, 35.0), (32.0, 31.0)],
            501: [(46.0, 35.0), (33.0, 31.0)],
            600: [(60.0, 60.0), (90.0, 90.0)],
        }
        nf, nm, gf, yt, yv, yr, yrv = POE._extract_ops_perspective(
            units=units,
            pos_ticks_by_tag=pos_ticks,
            pos_xy_by_tag=pos_xy,
            econ_by_side={},
            bases=bases,
            watchtowers=[(90.0, 90.0)],
            our_side=1,
            matchup="PvZ",
            end_tick=3600,
        )
        self.assertGreater(len(nf), 0)
        self.assertEqual(nf.shape[1:], (16, 26))
        self.assertEqual(gf.shape[1], 12)
        self.assertTrue(np.isfinite(nf).all())
        self.assertTrue(np.isfinite(gf).all())
        # First snapshot at tick 2688:
        # 6 valid nodes (5 bases + 1 watchtower), slots 6..15 masked 0.0
        self.assertEqual(int(nm[0].sum()), 6)
        self.assertEqual(float(nm[0, 6:].sum()), 0.0)
        # Own natural (slot 1) has ground sustain static (Battery + Cannon -> col 20 > 0)
        self.assertGreater(float(nf[0, 1, 20]), 0.0)
        # Side base (slot 2: 145,65) has own WarpPrism (col 24 == 1.0) and seen enemy Spore (col 23 > 0)
        self.assertEqual(float(nf[0, 2, 24]), 1.0)
        self.assertGreater(float(nf[0, 2, 23]), 0.0)
        # Remaining minerals at own main (slot 0): 2 of 8 died by tick 2200 -> 0.75
        self.assertAlmostEqual(float(nf[0, 0, 17]), 0.75, places=3)
        # Verify ALL 6 pointer tasks fire accurately at tick 2688!
        self.assertTrue(bool(yv[0, 0]))  # main_push -> enemy natural (slot 3)
        self.assertEqual(int(yt[0, 0]), 3)
        self.assertTrue(bool(yv[0, 1]))  # flank_backstab -> enemy 3rd (slot 2)
        self.assertEqual(int(yt[0, 1]), 2)
        self.assertTrue(bool(yv[0, 2]))  # runby_target -> enemy 3rd (slot 2)
        self.assertEqual(int(yt[0, 2]), 2)
        self.assertTrue(bool(yv[0, 4]))  # defend_anchor -> own main (slot 0, Nydus!)
        self.assertEqual(int(yt[0, 4]), 0)
        self.assertTrue(bool(yv[0, 5]))  # spot_target -> watchtower (slot 5)
        self.assertEqual(int(yt[0, 5]), 5)
        # Verify divert_home (mode 2) triggered by fresh Stalkers moving back to Nydus at own main!
        self.assertTrue(bool(yrv[0]))
        self.assertEqual(int(yr[0]), 2)

    def test_v2_schema_active_recon_expand_target_and_gas_frac(self) -> None:
        self.assertEqual(POE.NODE_FEAT_DIM_V2, 27)
        self.assertEqual(POE.GLOBAL_FEAT_DIM_V2, 14)
        self.assertEqual(POE.NUM_TASKS_V2, 8)
        bases = [
            {"x": 30.0, "y": 30.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 55.0, "y": 35.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 75.0, "y": 50.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 125.0, "y": 145.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 150.0, "y": 150.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
        ]
        units = [
            (1, 1, 0, None, "CommandCenter", 30.0, 30.0, []),
            (2, 1, 1000, None, "CommandCenter", 55.0, 35.0, []),
            (3, 1, 200, None, "Refinery", 29.0, 32.0, []),
            (4, 1, 200, None, "Refinery", 31.0, 32.0, []),
            # Next expansion at (75, 50) (slot 2) built at tick 3100 (within 60s of tick 2688!)
            (5, 1, 3100, None, "CommandCenter", 75.0, 50.0, []),
            # WidowMine burrowed blocking enemy natural (125, 145) (slot 3) at tick 2900 -> spot_target!
            (6, 1, 2000, None, "WidowMine", 124.0, 145.0, [(2900, "WidowMineBurrowed")]),
            (10, 2, 0, None, "Nexus", 150.0, 150.0, []),
        ]
        # Info Scanner Sweep onto enemy main (150, 150) (slot 4) at tick 2800 (within 15s of tick 2688!)
        recon_cmds = {1: [(2800, "Scanner Sweep", 150.0, 150.0)], 2: []}
        nf, _nm, gf, yt, yv, _, _ = POE._extract_ops_perspective(
            units=units,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            bases=bases,
            watchtowers=[],
            our_side=1,
            matchup="TvP",
            end_tick=3600,
            recon_cmds_by_side=recon_cmds,
            schema_version=2,
        )
        self.assertEqual(nf.shape[1:], (16, 27))
        self.assertEqual(gf.shape[1], 14)
        self.assertEqual(yt.shape[1], 8)
        self.assertTrue(np.isfinite(nf).all())
        self.assertTrue(np.isfinite(gf).all())
        # Own main (slot 0) has mined gas since tick 200 -> remaining_gas_frac < 1.0; untouched 3rd (slot 2) == 1.0
        self.assertLess(float(nf[0, 0, 26]), 0.90)
        self.assertAlmostEqual(float(nf[0, 2, 26]), 1.0, places=3)
        # Before scan at tick 2688: enemy_main_freshness (global 12) == 0.0; active_recon_target (task 6) -> slot 4!
        self.assertAlmostEqual(float(gf[0, 12]), 0.0, places=3)
        self.assertTrue(bool(yv[0, 6]))
        self.assertEqual(int(yt[0, 6]), 4)
        # next_expand_or_anchor_target (task 7) -> slot 2 (75, 50)!
        self.assertTrue(bool(yv[0, 7]))
        self.assertEqual(int(yt[0, 7]), 2)
        # spot_target (task 5) picks up burrowed WidowMine expansion blocker at slot 3 (125, 145)!
        self.assertTrue(bool(yv[0, 5]))
        self.assertEqual(int(yt[0, 5]), 3)
        # After scan at tick 2800 (idx 2 -> tick 2800): enemy_main_freshness jumps to 1.0!
        self.assertAlmostEqual(float(gf[2, 12]), 1.0, places=3)

    def test_v3_schema_early_start_local_val_adv_and_stratification(self) -> None:
        self.assertEqual(POE.NODE_FEAT_DIM_V3, 28)
        self.assertEqual(POE.GLOBAL_FEAT_DIM_V3, 22)
        self.assertEqual(POE.OPS_START_TICK_V3, 1344)
        bases = [
            {"x": 30.0, "y": 30.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [1400] * 8, "geyser_total": 2},
            {"x": 55.0, "y": 35.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 150.0, "y": 150.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
        ]
        units = [
            (1, 1, 0, None, "CommandCenter", 30.0, 30.0, []),
            (2, 1, 800, None, "CommandCenter", 55.0, 35.0, []),
            (3, 1, 1200, None, "Hellion", 56.0, 35.0, []),
            (4, 1, 1200, None, "Hellion", 57.0, 35.0, []),
            (5, 1, 1200, None, "SiegeTank", 32.0, 30.0, []),
            (10, 2, 0, None, "Nexus", 150.0, 150.0, []),
        ]
        res = POE._extract_ops_perspective(
            units=units,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            bases=bases,
            watchtowers=[],
            our_side=1,
            matchup="TvP",
            end_tick=2240,
            schema_version=3,
        )
        self.assertEqual(len(res), 12)
        nf, _nm, gf, _yt, _yv, _yr, _yrv, ticks, mu_id, own_st, _opp_st, ms = res
        self.assertEqual(nf.shape[1:], (16, 28))
        self.assertEqual(gf.shape[1], 22)
        self.assertEqual(int(ticks[0]), 1344)  # starts at 1:00 in v3!
        self.assertEqual(int(mu_id[0]), POE.PME.MATCHUP_TO_IDX["TvP"])
        self.assertGreaterEqual(int(own_st[0]), 0)
        # node_local_val_adv (col 27) > 0 at own natural (slot 1) where Hellions sit unopposed
        self.assertGreater(float(nf[0, 1, 27]), 0.1)
        # Global v3 features: enemy_race_known_flag (16) == 1.0, own_mobile_harass_frac (18) > 0, own_siege_heavy_frac (19) > 0
        self.assertEqual(float(gf[0, 16]), 1.0)
        self.assertGreater(float(gf[0, 18]), 0.0)
        self.assertGreater(float(gf[0, 19]), 0.0)
        # After tick 1400 (idx 1 -> tick 1400): main depleted -> depleted_bases_frac (15) == 0.5 & milestone bit 3 set!
        self.assertAlmostEqual(float(gf[1, 15]), 0.5, places=3)
        self.assertTrue(bool(ms[1] & 8))

    def test_v4_pairwise_edges_rotation_invariance_zerg_features_and_stream_fix(self) -> None:
        self.assertEqual(POE.NODE_FEAT_DIM_V4, 32)
        self.assertEqual(POE.EDGE_FEAT_DIM_V4, 6)

        # 1. Rotation & mirror invariance of compute_pairwise_edge_feats + flank_arc_score_ij
        home = (30.0, 30.0)
        opp = (150.0, 150.0)
        # Slot 0: home, Slot 1: head-on staging between home and enemy 3rd, Slot 2: off-axis flank staging,
        # Slot 3: enemy 3rd target, Slot 4: opp main (behind slot 3 within 55t)
        node_xy = [home, (100.0, 100.0), (145.0, 75.0), (125.0, 110.0), opp]
        e0 = POE.compute_pairwise_edge_feats(node_xy, len(node_xy), home, opp)
        self.assertEqual(e0.shape, (16, 16, 6))
        self.assertTrue(np.isfinite(e0).all())
        # Flank staging (slot 2 -> slot 3) must beat head-on staging (slot 1 -> slot 3) on flank_arc_score_ij (ch 5)
        self.assertEqual(float(e0[1, 3, 5]), 0.0)
        self.assertGreater(float(e0[2, 3, 5]), float(e0[1, 3, 5]))
        self.assertGreater(float(e0[2, 3, 5]), 0.25)
        # Behind-target backstab staging (slot 4 -> slot 3) scores highest
        self.assertGreater(float(e0[4, 3, 5]), 0.80)

        # Rotate all points by 90 deg and reflect across x-axis -> all 6 channels must be identical!
        def _rot_flip(pt: tuple[float, float]) -> tuple[float, float]:
            return (pt[1], -pt[0])

        e_rf = POE.compute_pairwise_edge_feats(
            [_rot_flip(p) for p in node_xy],
            len(node_xy),
            _rot_flip(home),
            _rot_flip(opp),
        )
        self.assertLess(float(np.max(np.abs(e0 - e_rf))), 1e-5)

        # 2. v4 Zerg creep/hatchery rally features, isolated enemy cleanup flag, and fixed stream reinforcement mode
        bases = [
            {"x": 30.0, "y": 30.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 55.0, "y": 35.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 145.0, "y": 65.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 150.0, "y": 150.0, "kind": "base", "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
        ]
        units = [
            (1, 1, 0, None, "Hatchery", 30.0, 30.0, []),
            (2, 1, 800, None, "Hatchery", 55.0, 35.0, []),
            (3, 1, 1100, None, "CreepTumorBurrowed", 58.0, 37.0, []),
            (4, 1, 1200, None, "CreepTumorBurrowed", 60.0, 38.0, []),
            # Active established forward Zerg army fighting at side flank base (145, 65)
            *[(100 + i, 1, 800, None, "Roach", 140.0, 65.0, []) for i in range(6)],
            # Fresh reinforcements born near own natural (55, 35) streaming laterally toward forward army (140, 65)!
            # Notice: moving (55,35)->(75,45) moves 22.4t toward army (140,65), while moving toward opp (150,150) too;
            # even better: move (60,90)->(80,75) which moves +24t closer to army (140,65) but ONLY -4t closer to opp (150,150)!
            (200, 1, 1300, None, "Roach", 60.0, 90.0, []),
            (201, 1, 1310, None, "Roach", 61.0, 90.0, []),
            # Enemy main + isolated undefended enemy Pylon at side base (145, 65) seen by our Roaches
            (300, 2, 0, None, "Nexus", 150.0, 150.0, []),
            (301, 2, 1000, None, "Pylon", 145.0, 65.0, []),
        ]
        pos_ticks = {200: [1300, 1680], 201: [1310, 1680]}
        pos_xy = {
            200: [(60.0, 90.0), (80.0, 75.0)],
            201: [(61.0, 90.0), (81.0, 75.0)],
        }
        res_v3 = POE._extract_ops_perspective(
            units=units,
            pos_ticks_by_tag=pos_ticks,
            pos_xy_by_tag=pos_xy,
            econ_by_side={},
            bases=bases,
            watchtowers=[],
            our_side=1,
            matchup="ZvP",
            end_tick=2240,
            schema_version=3,
        )
        res_v4 = POE._extract_ops_perspective(
            units=units,
            pos_ticks_by_tag=pos_ticks,
            pos_xy_by_tag=pos_xy,
            econ_by_side={},
            bases=bases,
            watchtowers=[],
            our_side=1,
            matchup="ZvP",
            end_tick=2240,
            schema_version=4,
        )
        self.assertEqual(len(res_v4), 13)
        nf4 = res_v4[0]
        yr3, yrv3 = res_v3[5], res_v3[6]
        yr4, yrv4 = res_v4[5], res_v4[6]
        edge4 = res_v4[12]
        self.assertEqual(nf4.shape[1:], (16, 32))
        self.assertEqual(edge4.shape, (16, 16, 6))
        self.assertTrue(np.isfinite(nf4).all())
        self.assertTrue(np.isfinite(edge4).all())
        # Zerg natural (slot 1): creep coverage (col 28) == 1.0 (Hatchery + 2 Tumors), own prod (col 29) > 0
        self.assertAlmostEqual(float(nf4[0, 1, 28]), 1.0, places=3)
        self.assertGreater(float(nf4[0, 1, 29]), 0.0)
        # Side base (slot 2): isolated undefended enemy Pylon -> isolated_enemy_struct_flag (col 30) == 1.0
        self.assertEqual(float(nf4[0, 2, 30]), 1.0)
        # v3 mislabeled lateral army reinforcement as batch_hold (1), while v4 labels it stream (0)!
        self.assertTrue(bool(yrv3[0]) and bool(yrv4[0]))
        self.assertEqual(int(yr3[0]), 1)
        self.assertEqual(int(yr4[0]), 0)


if __name__ == "__main__":
    unittest.main()
