"""Unit tests for tools/eval-loop/combat_dps_audit.py."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from types import SimpleNamespace as NS

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import combat_dps_audit as CDA


def _unit(
    tag: int,
    unit_type: int,
    alliance: int,
    x: float,
    y: float,
    hp: float,
    hp_max: float,
    shield: float = 0.0,
    shield_max: float = 0.0,
    cd: float = 0.0,
    order_ab: int = 0,
    order_tgt: int = 0,
    radius: float = 0.5,
    flying: bool = False,
) -> NS:
    orders = [NS(ability_id=order_ab, target_unit_tag=order_tgt)] if order_ab else []
    return NS(
        tag=tag,
        unit_type=unit_type,
        alliance=alliance,
        display_type=1,
        is_hallucination=False,
        is_flying=flying,
        pos=NS(x=x, y=y),
        health=hp,
        health_max=hp_max,
        shield=shield,
        shield_max=shield_max,
        weapon_cooldown=cd,
        radius=radius,
        orders=orders,
    )


def _obs(units: list[NS]) -> NS:
    return NS(raw_data=NS(units=units))


UID_NAMES = {
    73: "Zealot",
    74: "Stalker",
    48: "Marine",
    733: "DisruptorPhased",
}
WEAPON_TABLE = {
    73: [(1, 0.1, 1.2, 8.0)],
    74: [(3, 6.0, 1.87, 13.0)],
    48: [(3, 5.0, 0.86, 6.0)],
    733: [],
}


class TestCombatDpsAudit(unittest.TestCase):
    def test_weapon_ready_move_waste_stride_and_stuck_lag(self) -> None:
        # Stalker (range 6.0, r=0.5) vs enemy Stalker at x=55.5 (edge dist = 4.5 <= 6.0).
        # Tick 100: cd=20.0 (reloading), bot sends Move 7.5t back to x=42.5.
        # Ticks 104, 108, 112: cd=0.0 (weapon ready!), still executing Move(16) -> 3 ticks = 12L stuck lag.
        # Tick 116: switches to Attack(23), fires (cd rises 0 -> 30).
        enemy = _unit(200, 74, 4, 55.5, 50.0, 80.0, 80.0, 80.0, 80.0)
        frames = [
            (100, _obs([_unit(100, 74, 1, 50.0, 50.0, 80.0, 80.0, 80.0, 80.0, cd=20.0, order_ab=16), enemy])),
            (104, _obs([_unit(100, 74, 1, 49.5, 50.0, 80.0, 80.0, 80.0, 80.0, cd=0.0, order_ab=16), enemy])),
            (108, _obs([_unit(100, 74, 1, 49.0, 50.0, 80.0, 80.0, 80.0, 80.0, cd=0.0, order_ab=16), enemy])),
            (112, _obs([_unit(100, 74, 1, 48.6, 50.0, 80.0, 80.0, 80.0, 80.0, cd=0.0, order_ab=16), enemy])),
            (116, _obs([_unit(100, 74, 1, 48.6, 50.0, 80.0, 80.0, 80.0, 80.0, cd=30.0, order_ab=23, order_tgt=200), enemy])),
        ]
        sent = {
            "100": [{"ability": 16, "units": [100], "x": 42.5, "y": 50.0, "result": 1, "queued": False}],
            "116": [{"ability": 23, "units": [100], "target": 200, "result": 1, "queued": False}],
        }
        res = CDA.analyze_p1_frames(frames, sent, UID_NAMES, WEAPON_TABLE, step_loops=4)
        st = CDA.summarize_unit_bucket(
            CDA.Counter(res["unit_stats"]["Stalker"]),
            res["unit_streaks"]["Stalker"],
            res["unit_reload_mv_dists"]["Stalker"],
        )
        self.assertEqual(st["in_range_ticks"], 5)
        self.assertEqual(st["ready_in_range_ticks"], 3)
        self.assertAlmostEqual(st["in_range_cd_uptime_pct"], 40.0, places=1)
        self.assertAlmostEqual(st["ready_move_order_pct"], 100.0, places=1)
        self.assertAlmostEqual(st["ready_move_from_reload_pct"], 100.0, places=1)
        self.assertAlmostEqual(st["reload_move_stride_med_t"], 7.5, places=2)
        self.assertEqual(st["stuck_moving_lag_med_loops"], 12)
        self.assertEqual(st["shots_fired"], 1)

    def test_focus_fire_and_damaged_enemy_persistence(self) -> None:
        # Two enemies in range: e1 (30/160 = 18.8% low HP), e2 (160/160 = 100% HP).
        # Tick 100: all 3 Stalkers focus e1 -> focus_conc=1.0, targeting_weakest=3/3.
        # Tick 104: 2 Stalkers hit e1, 1 hits e2 -> focus_conc=2/3, distinct=2.
        e1 = _unit(201, 74, 4, 55.0, 50.0, 30.0, 80.0, 0.0, 80.0)
        e2 = _unit(202, 74, 4, 55.0, 51.0, 80.0, 80.0, 80.0, 80.0)
        frames = [
            (100, _obs([
                _unit(101, 74, 1, 50.0, 49.0, 80.0, 80.0, 80.0, 80.0, cd=10.0, order_ab=23, order_tgt=201),
                _unit(102, 74, 1, 50.0, 50.0, 80.0, 80.0, 80.0, 80.0, cd=10.0, order_ab=23, order_tgt=201),
                _unit(103, 74, 1, 50.0, 51.0, 80.0, 80.0, 80.0, 80.0, cd=10.0, order_ab=23, order_tgt=201),
                e1, e2,
            ])),
            (104, _obs([
                _unit(101, 74, 1, 50.0, 49.0, 80.0, 80.0, 80.0, 80.0, cd=6.0, order_ab=23, order_tgt=201),
                _unit(102, 74, 1, 50.0, 50.0, 80.0, 80.0, 80.0, 80.0, cd=6.0, order_ab=23, order_tgt=201),
                _unit(103, 74, 1, 50.0, 51.0, 80.0, 80.0, 80.0, 80.0, cd=6.0, order_ab=23, order_tgt=202),
                e1, e2,
            ])),
        ]
        res = CDA.analyze_p1_frames(frames, {}, UID_NAMES, WEAPON_TABLE)
        self.assertEqual(res["focus_ticks"], 2)
        self.assertAlmostEqual(res["focus_conc_sum"] / res["focus_ticks"], (1.0 + 2.0 / 3.0) / 2.0, places=3)
        self.assertEqual(res["damaged_enemy_ticks"], 2)
        st = CDA.summarize_unit_bucket(CDA.Counter(res["unit_stats"]["Stalker"]), [], [])
        self.assertAlmostEqual(st["targeting_weakest_pct"], 83.3, places=1)

    def test_blink_rescue_healthy_7s_cd_and_forward_melee(self) -> None:
        # Enemy Zealot at (56, 50).
        # Tag 101 (30% HP): rescue Blink back to (44, 50), survives through tick 260.
        # Tag 102 (90% HP): forward Blink onto Zealot at (54.5, 50) (melee_after=1.5t), dies before tick 200 (< 157L CD).
        # Tag 103 (90% HP): healthy Blink out of range from (50.5, 50) to (46.0, 50) (d 5.5 -> 10.0), survives.
        zealot = _unit(300, 73, 4, 56.0, 50.0, 100.0, 100.0, 50.0, 50.0)
        u101 = _unit(101, 74, 1, 50.0, 50.0, 48.0, 80.0, 0.0, 80.0, cd=10.0)
        u102 = _unit(102, 74, 1, 49.0, 50.0, 80.0, 80.0, 64.0, 80.0, cd=0.0)
        u103 = _unit(103, 74, 1, 50.5, 50.0, 80.0, 80.0, 64.0, 80.0, cd=10.0)
        frames = [
            (100, _obs([u101, u102, u103, zealot])),
            (144, _obs([u101, u102, u103, zealot])),
            (188, _obs([u101, u103, zealot])),  # 102 died at +88 < +157
            (260, _obs([u101, u103, zealot])),
        ]
        sent = {
            "100": [
                {"ability": 3687, "units": [101], "x": 44.0, "y": 50.0, "result": 1, "queued": False},
                {"ability": 3687, "units": [102], "x": 54.5, "y": 50.0, "result": 1, "queued": False},
                {"ability": 3687, "units": [103], "x": 46.0, "y": 50.0, "result": 1, "queued": False},
            ]
        }
        res = CDA.analyze_p1_frames(frames, sent, UID_NAMES, WEAPON_TABLE)
        bl = CDA.summarize_blink_events(res["blink_events"])
        self.assertEqual(bl["total"], 3)
        self.assertEqual(bl["rescue_lt45"], 1)
        self.assertAlmostEqual(bl["rescue_surv44_pct"], 100.0, places=1)
        self.assertEqual(bl["healthy_ge75"], 2)
        self.assertEqual(bl["healthy_out_of_range"], 1)
        self.assertEqual(bl["healthy_died_on_7s_cd"], 1)
        self.assertEqual(bl["forward_into_melee_lt4t"], 1)
        self.assertAlmostEqual(bl["weapon_ready_blink_pct"], 33.3, places=1)

    def test_disruptor_phased_orb_steer_and_hit_rate(self) -> None:
        # Orb 701 steered twice onto 2 enemy Marines at (55, 50) -> kills both on detonation tick 112.
        # Orb 702 unsteered, detonates at (50, 50) 5.0t away from Marines -> miss.
        m1 = _unit(401, 48, 4, 55.0, 50.0, 45.0, 45.0)
        m2 = _unit(402, 48, 4, 55.5, 50.5, 45.0, 45.0)
        m3 = _unit(403, 48, 4, 60.0, 50.0, 45.0, 45.0)
        frames = [
            (100, _obs([_unit(701, 733, 1, 51.0, 50.0, 100.0, 100.0), _unit(702, 733, 1, 50.0, 50.0, 100.0, 100.0), m1, m2, m3])),
            (104, _obs([_unit(701, 733, 1, 53.0, 50.0, 100.0, 100.0), _unit(702, 733, 1, 50.0, 50.0, 100.0, 100.0), m1, m2, m3])),
            (108, _obs([_unit(701, 733, 1, 55.0, 50.2, 100.0, 100.0), _unit(702, 733, 1, 50.0, 50.0, 100.0, 100.0), m1, m2, m3])),
            (112, _obs([m3])),  # Both orbs detonated; m1 & m2 died within 2.2t of orb 701
        ]
        sent = {
            "100": [{"ability": 16, "units": [701], "x": 55.0, "y": 50.0, "result": 1, "queued": False}],
            "104": [{"ability": 16, "units": [701], "x": 55.2, "y": 50.2, "result": 1, "queued": False}],
        }
        res = CDA.analyze_p1_frames(frames, sent, UID_NAMES, WEAPON_TABLE)
        ob = CDA.summarize_orb_results(res["orb_results"])
        self.assertEqual(ob["orbs_spawned"], 2)
        self.assertEqual(ob["orbs_steered"], 1)
        self.assertAlmostEqual(ob["steer_rate_pct"], 50.0, places=1)
        self.assertEqual(ob["total_steer_cmds"], 2)
        self.assertEqual(ob["orbs_detonated"], 2)
        self.assertEqual(ob["orbs_hit"], 1)
        self.assertAlmostEqual(ob["hit_rate_pct"], 50.0, places=1)
        self.assertEqual(ob["enemy_units_hit"], 2)
        self.assertEqual(ob["friendly_units_hit"], 0)

    def test_swapped_trade_and_markdown_render(self) -> None:
        a = {
            "s1": {
                "id": "s1",
                "race": "Protoss",
                "enemy_race": "Terran",
                "matchup": "PvT",
                "terrain": "open",
                "scoring_mode": "combat",
                "multifront": False,
                "winner": "Mothman-P1",
                "p1_net": 500.0,
            }
        }
        b = {
            "s1": {
                "id": "s1",
                "race": "Protoss",
                "enemy_race": "Terran",
                "matchup": "PvT",
                "terrain": "open",
                "scoring_mode": "combat",
                "multifront": False,
                "winner": "Mothman-P1",
                "p1_net": 200.0,  # baseline won by 200 as P1 -> candidate net as P2 is -200
            }
        }
        sw = CDA.summarize_swapped_trade(a, b)
        self.assertEqual(sw["games"], 2)
        self.assertEqual(sw["wins"], 1)
        self.assertEqual(sw["losses"], 1)
        self.assertAlmostEqual(sw["combined_net"], 300.0, places=1)
        self.assertAlmostEqual(sw["by_controlled_race"]["Protoss"]["net"], 500.0, places=1)
        self.assertAlmostEqual(sw["by_controlled_race"]["Terran"]["net"], -200.0, places=1)

        empty_arm = CDA.summarize_arm({}, UID_NAMES)
        md = CDA.render_markdown({
            "primary_label": "v2.6",
            "baseline_label": "default",
            "swapped_trade": sw,
            "arms": {"v2.6": empty_arm, "default": empty_arm},
        })
        self.assertIn("Swapped-Side Trade", md)
        self.assertIn("Blink & DisruptorPhased Orb Summary", md)
        self.assertIn("Coordination & Multimodal Movement Summary", md)
        self.assertTrue(all(ord(ch) <= 127 for ch in md))

    def test_overkill_aoe_overlap_and_multimodal_kite_entropy(self) -> None:
        # 4 Stalkers (13 base dmg each) all directly target a 20 HP enemy Stalker on tick 100:
        # shots 1 & 2 reach 26 >= 20 HP, so shots 3 & 4 are wasted lethal shots (2/4 = 50%).
        # Also 3 Psi Storms (1036): casts at tick 100 (55,50) and tick 120 (56.5,50.5) overlap (d=1.58<=2.5, dt=20<=44),
        # while cast at tick 160 (62,50) does not overlap -> 1/3 = 33.33% AoE overlap.
        # Move orders cover 4 distinct relative sectors (back, left, right, fwd) -> 2.000 bits entropy, bimodality 1.0.
        enemy = _unit(201, 74, 4, 56.0, 50.0, 20.0, 80.0, 0.0, 80.0)
        s1 = _unit(101, 74, 1, 50.0, 50.0, 80.0, 80.0, 80.0, 80.0)
        s2 = _unit(102, 74, 1, 50.0, 50.0, 80.0, 80.0, 80.0, 80.0)
        s3 = _unit(103, 74, 1, 50.0, 50.0, 80.0, 80.0, 80.0, 80.0)
        s4 = _unit(104, 74, 1, 50.0, 50.0, 80.0, 80.0, 80.0, 80.0)
        frames = [
            (100, _obs([s1, s2, s3, s4, enemy])),
            (120, _obs([s1, s2, s3, s4, enemy])),
            (160, _obs([s1, s2, s3, s4, enemy])),
        ]
        sent = {
            "100": [
                {"ability": 23, "units": [101, 102, 103, 104], "target": 201, "result": 1, "queued": False},
                {"ability": 1036, "units": [101], "x": 55.0, "y": 50.0, "result": 1, "queued": False},
            ],
            "120": [
                {"ability": 1036, "units": [102], "x": 56.5, "y": 50.5, "result": 1, "queued": False},
                {"ability": 16, "units": [101], "x": 46.0, "y": 50.0, "result": 1, "queued": False},  # back (180)
                {"ability": 16, "units": [102], "x": 50.0, "y": 54.0, "result": 1, "queued": False},  # left (+90)
                {"ability": 16, "units": [103], "x": 50.0, "y": 46.0, "result": 1, "queued": False},  # right (-90)
                {"ability": 16, "units": [104], "x": 54.0, "y": 50.0, "result": 1, "queued": False},  # fwd (0)
            ],
            "160": [
                {"ability": 1036, "units": [103], "x": 62.0, "y": 50.0, "result": 1, "queued": False},
            ],
        }
        res = CDA.analyze_p1_frames(frames, sent, UID_NAMES, WEAPON_TABLE)
        co = CDA.summarize_coordination_and_multimodality(
            res["overkill_total_shots"],
            res["overkill_wasted_shots"],
            res["overkill_multi_volleys"],
            res["overkill_wasted_volleys"],
            res["aoe_casts_total"],
            res["aoe_overlaps"],
            res["kite_dir_counts"],
        )
        self.assertEqual(co["total_direct_shots"], 4)
        self.assertEqual(co["wasted_lethal_shots"], 2)
        self.assertAlmostEqual(co["overkill_rate_pct"], 50.0, places=2)
        self.assertEqual(co["aoe_casts_total"], 3)
        self.assertEqual(co["aoe_overlaps"], 1)
        self.assertAlmostEqual(co["aoe_overlap_rate_pct"], 33.33, places=2)
        self.assertEqual(co["kite_move_cmds"], 4)
        self.assertAlmostEqual(co["kite_dir_entropy_bits"], 2.0, places=3)
        self.assertAlmostEqual(co["lateral_flank_pct"], 50.0, places=1)
        self.assertAlmostEqual(co["flank_bimodality"], 1.0, places=3)
        self.assertEqual(co["kite_dir_bins"]["back"], 1)
        self.assertEqual(co["kite_dir_bins"]["left"], 1)
        self.assertEqual(co["kite_dir_bins"]["right"], 1)
        self.assertEqual(co["kite_dir_bins"]["fwd"], 1)

    def test_remax_latency_and_bot_pid_inference(self) -> None:
        # Army peaks at 120 supply at tick 20000, drops to 75 at tick 20336 (delta 45 >= 35) with 1800 minerals,
        # rebounds +28 supply to 103 at tick 20896 (+560L = 25.0s).
        series = [
            (19800, 1200.0, 110.0, 180.0),
            (20000, 1500.0, 120.0, 190.0),
            (20336, 1800.0, 75.0, 145.0),
            (20560, 900.0, 88.0, 158.0),
            (20896, 600.0, 103.0, 173.0),
        ]
        lats = CDA._extract_remax_latencies(series)
        self.assertEqual(len(lats), 1)
        self.assertAlmostEqual(lats[0], 25.0, places=1)

        details = {
            "m_playerList": [
                {"m_workingSetSlotId": None, "m_name": b"QueenBot", "m_race": b"Zerg", "m_result": 2},
                {"m_workingSetSlotId": None, "m_name": b"Mothman-T", "m_race": b"Terran", "m_result": 1},
            ]
        }
        pid, race, opp, res = CDA._infer_bot_pid_and_race(Path("001_Mothman-T_vs_QueenBot.SC2Replay"), details)
        self.assertEqual((pid, race, opp, res), (2, "Terran", "QueenBot", "win"))

    def test_intel_freshness_recon_cadence_and_endgame_eco_buckets(self) -> None:
        # Synthetic Terran game lasting 22m (29568 loops):
        # - Home main at (30, 30) with 2 alive mineral patches; natural at (50, 30) with 2 alive patches
        # - Enemy main at (150, 150); enemy nat cluster at (130, 150)
        # - Info Scanner Sweep at 5m (6720) onto enemy main (150, 150) (no cloak enemies)
        # - SensorTower at (70, 50) at 9m (12096), Spotter SupplyDepot at (95, 95) (>18t from halls)
        # - Burrowed WidowMine exp-blocker at (131, 150) (<=7.5t from enemy nat)
        # - 2 OrbitalCommands, 1 PlanetaryFortress, 6 Refineries, 60 SCVs, 190 supply at 20m+
        units = [
            (1, 1, 0, None, "OrbitalCommand", 30.0, 30.0, []),
            (2, 1, 4000, None, "OrbitalCommand", 50.0, 30.0, []),
            (3, 1, 14000, None, "PlanetaryFortress", 70.0, 30.0, []),
            (4, 1, 12096, None, "SensorTower", 70.0, 50.0, []),
            (5, 1, 10000, None, "SupplyDepot", 95.0, 95.0, []),
            (6, 1, 11000, None, "WidowMine", 131.0, 150.0, [(11500, "WidowMineBurrowed")]),
            (7, 1, 2000, None, "Barracks", 36.0, 34.0, []),
            (8, 1, 5000, None, "Factory", 38.0, 34.0, []),
            (9, 1, 6000, None, "Starport", 40.0, 34.0, []),
            (100, 2, 0, None, "Nexus", 150.0, 150.0, []),
        ]
        for idx_w in range(60):
            units.append((200 + idx_w, 1, 0, None, "SCV", 28.0, 30.0, []))
        for idx_g in range(6):
            units.append((300 + idx_g, 1, 3000, None, "Refinery", 30.0 + idx_g * 5.0, 26.0, []))

        mineral_patches = [
            (26.0, 30.0, None),
            (26.5, 31.0, None),
            (46.0, 30.0, None),
            (46.5, 31.0, None),
            (130.0, 150.0, None),
            (130.5, 151.0, None),
        ]
        econ_by_side = {
            1: [
                (t, 400.0, 200.0, 1500.0, 600.0, 190.0 if t >= 26880 else 140.0, 200.0)
                for t in range(0, 29600, 224)
            ]
        }
        parsed = {
            "end_tick": 29568,
            "units": units,
            "pos_ticks": {},
            "pos_xy": {},
            "econ_by_side": econ_by_side,
            "mineral_patches": mineral_patches,
            "recon_cmds_by_side": {1: [(6720, "Scanner Sweep", 150.0, 150.0)], 2: []},
        }
        res = CDA.extract_intel_and_eco_metrics(parsed, our_pid=1, our_race="Terran")
        intel = res["intel"]
        self.assertGreater(intel["enemy_main_freshness_post3m"], 0.0)
        self.assertIsNotNone(intel["enemy_exp_freshness_post5m"])
        self.assertGreater(intel["mean_vision_spread_post5m"], 1.0)
        self.assertEqual(intel["tools"]["info_scans"]["count"], 1)
        self.assertAlmostEqual(intel["tools"]["info_scans"]["first_sec"], 300.0, places=1)
        self.assertEqual(intel["tools"]["sensor_towers"]["count"], 1)
        self.assertEqual(intel["tools"]["spotter_pylons_or_depots"]["count"], 1)
        self.assertEqual(intel["tools"]["exp_blockers_planted"]["count"], 1)

        b20 = res["eco_buckets"]["20m+"]
        self.assertAlmostEqual(b20["active_mining_bases"], 2.0, places=1)
        self.assertAlmostEqual(b20["workers"], 60.0, places=1)
        self.assertAlmostEqual(b20["workers_at_180plus"], 60.0, places=1)
        self.assertAlmostEqual(b20["active_gas_geysers"], 6.0, places=1)
        self.assertAlmostEqual(b20["orbitals"], 2.0, places=1)
        self.assertAlmostEqual(b20["planetaries"], 1.0, places=1)
        self.assertAlmostEqual(b20["prod_sites"], 3.0, places=1)

        # Verify Markdown renderer renders both new sections cleanly in ASCII
        md = CDA.render_upgrade_endgame_markdown({
            "replays_audited": 1,
            "upgrade_audit": {
                "Terran": {
                    "games": 1,
                    "games_ge_8m": 1,
                    "mean_real_upgrades": 3.0,
                    "zero_upgrade_games_ge_8m": 0,
                    "upgrades": {},
                }
            },
            "endgame_audit": {},
            "intel_audit": {
                "Terran": {
                    "games": 1,
                    "freshness": {
                        "enemy_main_freshness_post3m": {
                            "bot_median": 0.42,
                            "bot_mean": 0.42,
                            "pro_p25": 0.3,
                            "pro_median": 0.5,
                            "pro_p75": 0.7,
                            "delta_vs_pro_med": -0.08,
                        }
                    },
                    "tools": {
                        "info_scans": {
                            "bot_use_rate_pct": 100.0,
                            "bot_mean_count": 1.0,
                            "bot_first_med_sec": 300.0,
                            "pro_use_rate_pct": 85.0,
                            "pro_mean_count": 3.2,
                            "pro_first_med_sec": 290.0,
                        }
                    },
                }
            },
            "eco_curve_audit": {
                "Terran": {
                    "20m+": {
                        "games": 1,
                        "active_mining_bases": {"bot_mean": 2.0, "pro_mean": 2.8},
                        "workers": {"bot_mean": 60.0, "pro_mean": 57.1},
                        "workers_at_180plus": {"bot_mean": 60.0, "pro_mean": 57.1},
                        "active_gas_geysers": {"bot_mean": 6.0, "pro_mean": 8.0},
                        "orbitals": {"bot_mean": 2.0, "pro_mean": 4.2},
                        "planetaries": {"bot_mean": 1.0, "pro_mean": 1.2},
                        "prod_sites": {"bot_mean": 3.0, "pro_mean": 11.0},
                    }
                }
            },
        })
        self.assertIn("Intel Freshness & Active Recon Cadence vs Pro IQR", md)
        self.assertIn("Endgame Eco Curves vs Pro IQR", md)
        self.assertTrue(all(ord(ch) <= 127 for ch in md))

    def test_apm_burst_camera_and_macro_hygiene_metrics(self) -> None:
        # 2-minute game (2688 loops):
        # - Player user_id=0:
        #   - Bucket 1 (loops 224..447): 40 SCmd + 10 SCmdUpdateTargetPoint + 5 SCmdUpdateTargetUnit = 55 cmds,
        #     plus 30 SSelectionDeltaEvent + 5 SControlGroupUpdateEvent = 90 APM events -> peak 10s = 330 cmds/m, 540 APM.
        #   - Bucket 5 (loops 1120..1343): 15 SCmd + 10 SSelectionDelta = 25 APM events.
        #   - Total: 70 cmds (35.0/m), 40 sel (20.0/m), 5 grp (2.5/m) -> APM = 57.5/m; 240 camera updates -> 120.0/m.
        # - Opponent user_id=1 events must be completely ignored.
        evs: list[dict[str, object]] = []
        for i in range(40):
            evs.append({"_event": "NNet.Game.SCmdEvent", "_userid": {"m_userId": 0}, "_gameloop": 224 + i})
        for i in range(10):
            evs.append({"_event": "NNet.Game.SCmdUpdateTargetPointEvent", "_userid": {"m_userId": 0}, "_gameloop": 280 + i})
        for i in range(5):
            evs.append({"_event": "NNet.Game.SCmdUpdateTargetUnitEvent", "_userid": {"m_userId": 0}, "_gameloop": 300 + i})
        for i in range(30):
            evs.append({"_event": "NNet.Game.SSelectionDeltaEvent", "_userid": {"m_userId": 0}, "_gameloop": 320 + i})
        for i in range(5):
            evs.append({"_event": "NNet.Game.SControlGroupUpdateEvent", "_userid": {"m_userId": 0}, "_gameloop": 360 + i})
        for i in range(15):
            evs.append({"_event": "NNet.Game.SCmdEvent", "_userid": {"m_userId": 0}, "_gameloop": 1120 + i})
        for i in range(10):
            evs.append({"_event": "NNet.Game.SSelectionDeltaEvent", "_userid": {"m_userId": 0}, "_gameloop": 1150 + i})
        for i in range(240):
            evs.append({"_event": "NNet.Game.SCameraUpdateEvent", "_userid": {"m_userId": 0}, "_gameloop": 10 + i * 10})
        # Noise from opponent userId=1
        for i in range(500):
            evs.append({"_event": "NNet.Game.SCmdEvent", "_userid": {"m_userId": 1}, "_gameloop": 224 + (i % 100)})

        apm = CDA.extract_apm_burst_metrics(evs, our_user_id=0, end_tick=2688)
        self.assertAlmostEqual(apm["effective_cmds_per_min"], 35.0, places=1)
        self.assertAlmostEqual(apm["selections_per_min"], 20.0, places=1)
        self.assertAlmostEqual(apm["control_groups_per_min"], 2.5, places=1)
        self.assertAlmostEqual(apm["apm"], 57.5, places=1)
        self.assertAlmostEqual(apm["camera_per_min"], 120.0, places=1)
        self.assertAlmostEqual(apm["peak_10s_cmds_per_min"], 330.0, places=1)
        self.assertAlmostEqual(apm["peak_10s_apm"], 540.0, places=1)

        zero_apm = CDA.extract_apm_burst_metrics([], our_user_id=0, end_tick=0)
        self.assertEqual(zero_apm["apm"], 0.0)
        self.assertEqual(zero_apm["peak_10s_cmds_per_min"], 0.0)

        # Wasted Terran upgrades: PersonalCloaking with 1 Ghost (<2) + DrillClaws with 2 Mines (<3)
        h_terran_bad = CDA.extract_early_gas_and_hygiene_metrics(
            "Terran",
            12000,
            {1: 1200, 2: 6700, 3: 8500, 4: 10000},
            {"PersonalCloaking", "DrillClaws", "Stimpack"},
            ghost_count=1,
            widow_mine_count=2,
            shield_battery_count=0,
        )
        self.assertEqual(h_terran_bad["gas_started_by_5m"], 2)
        self.assertEqual(h_terran_bad["gas_started_by_7m"], 3)
        self.assertTrue(h_terran_bad["personal_cloaking_wasted"])
        self.assertTrue(h_terran_bad["drill_claws_wasted"])
        self.assertEqual(h_terran_bad["wasted_upgrades"], ["PersonalCloaking", "DrillClaws"])
        self.assertEqual(h_terran_bad["wasted_upgrade_count"], 2)

        # Legitimate Terran upgrades: 2 Ghosts + 3 Widow Mines -> 0 wasted
        h_terran_ok = CDA.extract_early_gas_and_hygiene_metrics(
            "Terran",
            12000,
            {1: 1200, 2: 4000, 3: 6000},
            {"PersonalCloaking", "DrillClaws"},
            ghost_count=2,
            widow_mine_count=3,
            shield_battery_count=0,
        )
        self.assertFalse(h_terran_ok["personal_cloaking_wasted"])
        self.assertFalse(h_terran_ok["drill_claws_wasted"])
        self.assertEqual(h_terran_ok["wasted_upgrade_count"], 0)

        # Short Protoss game (<5m): gas@5m and gas@7m are None; Shield Batteries counted
        h_protoss_short = CDA.extract_early_gas_and_hygiene_metrics(
            "Protoss",
            5000,
            {1: 1100, 2: 2600},
            {"WarpGateResearch"},
            ghost_count=0,
            widow_mine_count=0,
            shield_battery_count=3,
        )
        self.assertIsNone(h_protoss_short["gas_started_by_5m"])
        self.assertIsNone(h_protoss_short["gas_started_by_7m"])
        self.assertEqual(h_protoss_short["shield_batteries"], 3)

        # Aggregate + Markdown rendering verification
        apm_audit, hyg_audit = CDA.summarize_apm_burst_and_hygiene([
            {"our_race": "Terran", "apm_burst": apm, "macro_hygiene": h_terran_bad},
            {"our_race": "Terran", "apm_burst": apm, "macro_hygiene": h_terran_ok},
            {"our_race": "Protoss", "apm_burst": apm, "macro_hygiene": h_protoss_short},
        ])
        self.assertEqual(apm_audit["All"]["games"], 3)
        self.assertEqual(apm_audit["All"]["pro_ref"]["apm_p25"], 278.0)
        self.assertEqual(hyg_audit["Terran"]["personal_cloaking_wasted_games"], 1)
        self.assertEqual(hyg_audit["Terran"]["personal_cloaking_games"], 2)
        self.assertEqual(hyg_audit["Terran"]["drill_claws_wasted_games"], 1)
        self.assertEqual(hyg_audit["Terran"]["gas_5m_mean"], 2.5)
        self.assertEqual(hyg_audit["Protoss"]["shield_batteries_mean"], 3.0)

        md = CDA.render_upgrade_endgame_markdown({
            "replays_audited": 3,
            "upgrade_audit": {},
            "endgame_audit": {},
            "intel_audit": {},
            "eco_curve_audit": {},
            "apm_burst_audit": apm_audit,
            "macro_hygiene_audit": hyg_audit,
        })
        self.assertIn("APM, Effective Commands, Peak 10s Burst & Camera Cadence vs Pro IQR", md)
        self.assertIn("Early Gas (5:00/7:00), Wasted Upgrades & Protoss Shield Batteries", md)
        self.assertIn("278..401", md)
        self.assertIn("1/2", md)
        self.assertIn("3.00 (pro 3.74)", md)
        self.assertTrue(all(ord(ch) <= 127 for ch in md))

    def test_peak_10s_ability_breakdown_tracks_rally_spam_and_matchups(self) -> None:
        # 6-minute game (8064 loops). Peak 10s bucket at t=6720..6943 (300s):
        # 10 RallyBuilding SCmdEvent + 70 RallyBuilding SCmdUpdateTargetPointEvent = 80 Rally cmds,
        # plus 15 Attack SCmdEvent + 5 Move SCmdEvent = 100 total cmds -> 600/m, 80.0% RallyBuilding.
        evs: list[dict[str, object]] = []
        for i in range(10):
            evs.append({
                "_event": "NNet.Game.SCmdEvent",
                "_userid": {"m_userId": 0},
                "_gameloop": 6720 + i * 2,
                "m_abil": {"m_abilLink": 102, "m_abilCmdIndex": 0},
                "m_data": {"TargetPoint": {"x": 100, "y": 100}},
            })
            for j in range(7):
                evs.append({
                    "_event": "NNet.Game.SCmdUpdateTargetPointEvent",
                    "_userid": {"m_userId": 0},
                    "_gameloop": 6720 + i * 2 + 1,
                })
        for i in range(15):
            evs.append({
                "_event": "NNet.Game.SCmdEvent",
                "_userid": {"m_userId": 0},
                "_gameloop": 6800 + i,
                "m_abil": {"m_abilLink": 45, "m_abilCmdIndex": 0},
                "m_data": {"TargetPoint": {"x": 200, "y": 200}},
            })
        for i in range(5):
            evs.append({
                "_event": "NNet.Game.SCmdEvent",
                "_userid": {"m_userId": 0},
                "_gameloop": 6850 + i,
                "m_abil": {"m_abilLink": 42, "m_abilCmdIndex": 0},
                "m_data": {"TargetPoint": {"x": 150, "y": 150}},
            })
        apm = CDA.extract_apm_burst_metrics(evs, our_user_id=0, end_tick=8064, base_build=75689)
        bd = apm["peak_10s_ability_breakdown"]
        self.assertEqual(bd["bucket_sec"], 300)
        self.assertEqual(bd["total_cmds"], 100)
        self.assertEqual(bd["rally_cmds"], 80)
        self.assertAlmostEqual(bd["rally_pct"], 80.0, places=1)
        self.assertEqual(bd["top_abilities"][0]["ability"], "RallyBuilding")
        self.assertEqual(bd["top_abilities"][1]["ability"], "Attack")
        self.assertEqual(bd["top_abilities"][2]["ability"], "Move")

        apm_audit, _ = CDA.summarize_apm_burst_and_hygiene([
            {"our_race": "Protoss", "matchup": "PvZ", "apm_burst": apm, "macro_hygiene": {}},
        ])
        self.assertAlmostEqual(
            apm_audit["Protoss"]["peak_10s_ability_breakdown"]["rally_share_pct"], 80.0, places=1
        )
        self.assertAlmostEqual(
            apm_audit["by_matchup"]["PvZ"]["peak_10s_ability_breakdown"]["rally_share_pct"],
            80.0,
            places=1,
        )
        md = CDA.render_upgrade_endgame_markdown({
            "replays_audited": 1,
            "upgrade_audit": {},
            "endgame_audit": {},
            "intel_audit": {},
            "eco_curve_audit": {},
            "apm_burst_audit": apm_audit,
            "macro_hygiene_audit": {},
        })
        self.assertIn("Peak 10s Burst Ability Breakdown", md)
        self.assertIn("RallyBuilding 80.0%", md)
        self.assertIn("| PvZ |", md)
        self.assertTrue(all(ord(ch) <= 127 for ch in md))


if __name__ == "__main__":
    unittest.main()
