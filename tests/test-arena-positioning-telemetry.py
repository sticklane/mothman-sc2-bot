#!/usr/bin/env python3
"""Unit tests for Loop 76 P4 Tactics Arena positioning telemetry & scenario catalog upgrades."""

from __future__ import annotations

import argparse
import importlib.util
import json
import sys
import types
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
ARENA_SCRIPT = REPO_ROOT / "tools" / "sc2-tactics-arena.py"
SCENARIOS_JSON = REPO_ROOT / "tools" / "arena-scenarios.json"


def _load_arena_module():
    mod_name = "_sc2_tactics_arena_test_mod"
    if mod_name in sys.modules:
        return sys.modules[mod_name]
    spec = importlib.util.spec_from_file_location(mod_name, ARENA_SCRIPT)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


def _mk_proto_unit(unit_type: int, x: float, y: float, weapon_cooldown: float = 0.0, order_abs: tuple[int, ...] = ()):
    return types.SimpleNamespace(
        unit_type=unit_type,
        pos=types.SimpleNamespace(x=x, y=y),
        weapon_cooldown=weapon_cooldown,
        orders=[types.SimpleNamespace(ability_id=a) for a in order_abs],
    )


class TestArenaPositioningTelemetry(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.arena = _load_arena_module()

    def test_replay_origin_keeps_map_axes_and_checks_the_actual_structure(self):
        a = self.arena
        spec = a.SkirmishSpec("contact", "Protoss", "Terran", "replay contact",
                              [("nexus", 1, 0, 0)], [("marine", 1, -7, 3)],
                              map="Replay.SC2Map", terrain="natural-expand",
                              replay_origin=[117.5, 28.5])
        terrain = a.MapTerrainAnalyzer.__new__(a.MapTerrainAnalyzer)
        terrain.w = terrain.h = 180
        terrain.snap_pathable = lambda x, y, **_: (x, y)
        terrain.sites = {"natural-expand": a.ArenaSite("natural-expand", 120, 60)}
        self.assertFalse(a.validate_scenarios([spec]))
        self.assertEqual(terrain.resolve_spawn_point(spec, "marine", -7, 3), (110.5, 31.5))
        site = terrain.scenario_site(spec)
        nexus = _mk_proto_unit(a.UNIT_IDS["nexus"], 117.5, 28.5)
        self.assertFalse(a.formation_check(spec, site, [nexus], [])["displaced"])
        nexus.pos.x += 5
        self.assertTrue(a.formation_check(spec, site, [nexus], [])["displaced"])
        spec.replay_origin = [181, 95]
        with self.assertRaises(ValueError):
            terrain.scenario_site(spec)
        for invalid in ([True, 9], [0, 1], [42], ["x", "y"]):
            spec.replay_origin = invalid
            self.assertTrue(a.validate_scenarios([spec]))
        spec.replay_origin = [20, 20]
        spec.map = ""
        self.assertTrue(a.validate_scenarios([spec]))

    def test_surviving_hp_loss_ignores_dead_units_and_later_summons(self):
        units = [
            types.SimpleNamespace(tag=1, health=55, shield=10),
            types.SimpleNamespace(tag=2, health=75, shield=5),
            types.SimpleNamespace(tag=3, health=40, shield=0),
        ]
        self.assertEqual(self.arena.survivor_hp_shortfall(units, {1: 90, 2: 70, 4: 100}), 25)

    def test_energy_or_a_temporary_weapon_cannot_secure_a_knockout(self):
        a = self.arena
        ground = [_mk_proto_unit(110, 0, 0) for _ in range(12)] + [_mk_proto_unit(109, 1, 0)]
        for uid, energy in ((56, 50), (495, 30), (78, 75)):
            flyers = [_mk_proto_unit(uid, 5, i) for i in range(2)]
            for u in flyers:
                u.energy = energy
            self.assertTrue(a.side_can_damage_other(flyers, ground))
            for left, right in ((ground, flyers), (flyers, ground)):
                self.assertEqual(a.combat_stop(left, right, False, 280), (None, 0))
        turret = _mk_proto_unit(31, 2, 0)
        self.assertIn(turret.unit_type, a.COMBAT_IDS)
        self.assertEqual(a.units_total_value([turret]), 0)
        self.assertEqual(a.units_type_counts([turret]), {"auto-turret": 1})
        spent = _mk_proto_unit(56, 3, 0)
        spent.energy = 0
        self.assertEqual(a.combat_stop([spent, turret], ground, True, 280), (None, 0))
        self.assertEqual(a.combat_stop([spent], ground, True, 280), ("mutual_incapable", 0))
        self.assertEqual(a.combat_stop([turret], [_mk_proto_unit(82, 0, 0)], True, 280), (None, 0))

    def test_sustained_weapon_must_reach_every_remaining_target(self):
        a = self.arena
        banshee = _mk_proto_unit(55, 2, 0)
        roach = _mk_proto_unit(110, 0, 0)
        observer = _mk_proto_unit(82, 1, 0)
        self.assertEqual(a.combat_stop([banshee], [roach, observer], True, 280), (None, 0))
        self.assertEqual(a.combat_stop([banshee], [roach], True, 280), ("ko_incapable_survivors", 1))
        self.assertEqual(a.combat_stop([roach], [banshee], True, 280), ("ko_incapable_survivors", 2))
        self.assertEqual(a.combat_stop([roach], [banshee], True, 8), (None, 0))
        marine = _mk_proto_unit(48, 3, 0)
        self.assertEqual(a.combat_stop([marine], [observer], True, 280), ("ko_unarmed_only", 1))
        self.assertEqual(a.combat_stop([observer], [observer], True, 280), ("mutual_unarmed", 0))
        self.assertEqual(a.combat_stop([roach], [marine], True, 280), (None, 0))
        self.assertEqual(a.combat_stop([], [marine], True, 280), ("ko_eliminated", 2))
        self.assertEqual(a.combat_stop([marine], [], True, 280), ("ko_eliminated", 1))
        self.assertEqual(a.combat_stop([], [], True, 280), ("mutual_eliminated", 0))
        self.assertEqual(a.combat_stop([marine], [observer], True, 100, True), (None, 0))

    def test_colossus_is_ground_and_accepts_air_weapons(self):
        a = self.arena
        tall = _mk_proto_unit(4, 0, 0)
        stalker = _mk_proto_unit(74, 0, 0)
        roach = _mk_proto_unit(110, 4, 0)
        corruptor = _mk_proto_unit(112, 4, 0)
        self.assertNotIn(tall.unit_type, a.AIR_UNIT_IDS)
        for attacker in (roach, corruptor, _mk_proto_unit(35, 4, 0), _mk_proto_unit(78, 4, 0)):
            with self.subTest(shooter=attacker.unit_type):
                self.assertTrue(a.side_can_damage_other([attacker], [tall], is_dummy=True))
                self.assertTrue(a.can_finish_survivors([attacker], [tall]))
        viper = _mk_proto_unit(499, 4, 0)
        viper.energy = 150
        self.assertFalse(a.side_can_damage_other([viper], [tall]))
        self.assertFalse(a.side_can_damage_other([corruptor], [stalker]))
        self.assertFalse(a.can_finish_survivors([corruptor], [tall, stalker]))
        self.assertEqual(a.combat_stop([corruptor], [tall, stalker], True, 48), (None, 0))
        self.assertEqual(a.combat_stop([corruptor], [tall], True, 48), ("ko_incapable_survivors", 1))
        self.assertEqual(a.combat_stop([tall], [corruptor], True, 48), ("ko_incapable_survivors", 2))
        self.assertEqual(a.combat_stop([roach], [tall], True, 48), (None, 0))

    def test_ground_attack_must_be_observed_before_crediting_a_transformation_or_spray(self):
        a = self.arena
        cor = _mk_proto_unit(112, 2, 0)
        nexus = _mk_proto_unit(59, 0, 0)
        probe = _mk_proto_unit(84, 1, 0)
        self.assertEqual(a.combat_stop([cor], [nexus, probe], True, 48), (None, 0))
        viking = _mk_proto_unit(35, 3, 0)
        overseer = _mk_proto_unit(129, 5, 0)
        ultra = _mk_proto_unit(109, 1, 0)
        self.assertEqual(a.combat_stop([viking], [overseer, ultra], True, 48), (None, 0))
        bane = _mk_proto_unit(9, 3, 0)
        self.assertEqual(a.combat_stop([bane], [nexus], True, 48), (None, 0))

    def test_stasis_records_unique_victims_and_penalizes_mass_freezes(self) -> None:
        seen = {}
        spec = types.SimpleNamespace(non_combat_objective="stasis-and-utility",
                                     non_combat_params={"variant": "stasis-defuse"})
        state = {"nc": {"allies_frozen_tags": seen, "traps_cleared": 2,
                        "allies_crossed_tags": set(range(6))}}
        def score():
            return self.arena.evaluate_non_combat_objective(spec, state, 100, 0, 0)

        self.assertEqual(score()[1], 100)
        units = [types.SimpleNamespace(tag=i, unit_type=105, buff_ids=buffs)
                 for i, buffs in enumerate(([129], [72], [72, 129], [129], [129], [], [27]))]
        self.arena.track_stasis(seen, units)
        self.arena.track_stasis(seen, units[1:])
        self.assertEqual(seen, dict.fromkeys(range(5), "zergling"))
        passed, result, metrics, _ = score()
        self.assertFalse(passed)
        self.assertEqual(result, 65)
        self.assertEqual(metrics["allies_frozen"], 5)

    def test_concave_arc_width_clump_vs_wide_arc(self) -> None:
        enemy = [{"type": "stalker", "x": 95.0, "y": 80.0}]
        # Clumped single-file column along forward axis (y == 80.0 -> perpendicular spread == 0.0)
        clumped = [
            {"type": "stalker", "x": 85.0 - 0.5 * i, "y": 80.0, "weapon_cooldown": 0.4}
            for i in range(6)
        ]
        f_clump = self.arena.compute_positioning_frame_metrics(clumped, enemy)
        self.assertTrue(f_clump["valid"])
        self.assertAlmostEqual(f_clump["concave_arc_width"], 0.0, places=2)

        # Wide U-concave arc spanning y in [75.0, 85.0] -> perpendicular width == 10.0t
        wide_arc = [
            _mk_proto_unit(74, 87.0, 75.0, weapon_cooldown=0.5),
            _mk_proto_unit(74, 86.0, 77.5, weapon_cooldown=0.5),
            _mk_proto_unit(74, 85.5, 80.0, weapon_cooldown=0.5),
            _mk_proto_unit(74, 86.0, 82.5, weapon_cooldown=0.5),
            _mk_proto_unit(74, 87.0, 85.0, weapon_cooldown=0.5),
        ]
        f_arc = self.arena.compute_positioning_frame_metrics(wide_arc, enemy)
        self.assertTrue(f_arc["valid"])
        self.assertAlmostEqual(f_arc["concave_arc_width"], 10.0, places=2)
        agg = self.arena.aggregate_positioning_metrics([f_arc])
        self.assertGreater(agg["concave_arc_width"], 9.5)

    def test_role_inversion_tanks_in_front_vs_behind_marines(self) -> None:
        enemy = [{"type": "roach", "x": 95.0, "y": 80.0}]
        # Inverted (sc2-real-t02 failure): Tanks (x=86) ahead of Marines (x=82)
        inverted_p1 = [
            {"type": "siege-tank-sieged", "x": 86.0, "y": 79.0},
            {"type": "siege-tank-sieged", "x": 86.0, "y": 81.0},
            {"type": "marine", "x": 82.0, "y": 78.0},
            {"type": "marine", "x": 82.0, "y": 80.0},
            {"type": "marine", "x": 82.0, "y": 82.0},
        ]
        f_inv = self.arena.compute_positioning_frame_metrics(inverted_p1, enemy)
        self.assertTrue(f_inv["role_check_valid"])
        self.assertTrue(f_inv["role_inverted"])
        self.assertEqual(self.arena.aggregate_positioning_metrics([f_inv])["role_inversion_pct"], 100.0)

        # Proper screen: Marines (x=86) ahead of Tanks (x=82)
        screened_p1 = [
            {"type": "siege-tank-sieged", "x": 82.0, "y": 79.0},
            {"type": "siege-tank-sieged", "x": 82.0, "y": 81.0},
            {"type": "marine", "x": 86.0, "y": 78.0},
            {"type": "marine", "x": 86.0, "y": 80.0},
            {"type": "marine", "x": 86.0, "y": 82.0},
        ]
        f_ok = self.arena.compute_positioning_frame_metrics(screened_p1, enemy)
        self.assertTrue(f_ok["role_check_valid"])
        self.assertFalse(f_ok["role_inverted"])
        self.assertEqual(self.arena.aggregate_positioning_metrics([f_ok])["role_inversion_pct"], 0.0)

        # Mixed 50/50 frames
        self.assertEqual(self.arena.aggregate_positioning_metrics([f_inv, f_ok])["role_inversion_pct"], 50.0)

        # Single-role squad (no frontline/backline split) -> 0.0%
        pure_stalkers = [{"type": "stalker", "x": 84.0, "y": 80.0 + i} for i in range(4)]
        f_single = self.arena.compute_positioning_frame_metrics(pure_stalkers, enemy)
        self.assertFalse(f_single["role_check_valid"])
        self.assertEqual(self.arena.aggregate_positioning_metrics([f_single])["role_inversion_pct"], 0.0)

    def test_anti_splash_clump_score_drops_on_spread_and_zero_without_splash(self) -> None:
        enemy_splash = [{"type": "archon", "x": 92.0, "y": 80.0}]
        enemy_no_splash = [{"type": "zealot", "x": 92.0, "y": 80.0}]

        # Tightly clumped 5 hydralisks within 0.5t of each other (4 neighbors each!)
        clumped = [{"type": "hydralisk", "x": 85.0 + 0.1 * i, "y": 80.0} for i in range(5)]
        f_clump = self.arena.compute_positioning_frame_metrics(clumped, enemy_splash)
        self.assertTrue(f_clump["splash_check_valid"])
        self.assertAlmostEqual(f_clump["anti_splash_clump"], 4.0, places=2)

        # Spread 3.0t apart (> 2.2t splash neighbor threshold -> 0 neighbors each!)
        spread = [{"type": "hydralisk", "x": 85.0, "y": 74.0 + 3.0 * i} for i in range(5)]
        f_spread = self.arena.compute_positioning_frame_metrics(spread, enemy_splash)
        self.assertTrue(f_spread["splash_check_valid"])
        self.assertAlmostEqual(f_spread["anti_splash_clump"], 0.0, places=2)

        agg_clump = self.arena.aggregate_positioning_metrics([f_clump])
        agg_spread = self.arena.aggregate_positioning_metrics([f_spread])
        self.assertGreater(agg_clump["anti_splash_clump_score"], agg_spread["anti_splash_clump_score"])

        # No enemy splash alive -> splash_check_valid False, aggregate 0.0
        f_nosplash = self.arena.compute_positioning_frame_metrics(clumped, enemy_no_splash)
        self.assertFalse(f_nosplash["splash_check_valid"])
        self.assertEqual(self.arena.aggregate_positioning_metrics([f_nosplash])["anti_splash_clump_score"], 0.0)

    def test_dps_active_pct_bounds_and_activity(self) -> None:
        enemy = [{"type": "roach", "x": 90.0, "y": 80.0}]
        # Marine range = 5.0 -> eligible within 7.0t (x >= 83.0):
        # u1: active via weapon_cooldown > 0 (in range)
        # u2: active via attack order 23 (in range)
        # u3: idle/moving in range (eligible, NOT active)
        # u4: far away at x=70.0 (not eligible)
        # u5: pure caster (viper) -> excluded from auto-attack DPS denominator
        p1 = [
            _mk_proto_unit(48, 86.0, 80.0, weapon_cooldown=0.6),
            _mk_proto_unit(48, 85.0, 81.0, weapon_cooldown=0.0, order_abs=(23,)),
            _mk_proto_unit(48, 85.0, 79.0, weapon_cooldown=0.0, order_abs=(16,)),
            _mk_proto_unit(48, 70.0, 80.0, weapon_cooldown=0.0, order_abs=(16,)),
            _mk_proto_unit(499, 86.0, 82.0, weapon_cooldown=0.0, order_abs=()),
        ]
        f = self.arena.compute_positioning_frame_metrics(p1, enemy)
        self.assertEqual(f["dps_eligible"], 3)
        self.assertEqual(f["dps_active"], 2)
        agg = self.arena.aggregate_positioning_metrics([f])
        self.assertAlmostEqual(agg["dps_active_pct"], 66.7, places=1)
        self.assertGreaterEqual(agg["dps_active_pct"], 0.0)
        self.assertLessEqual(agg["dps_active_pct"], 100.0)

        # Empty frame safety
        empty_agg = self.arena.aggregate_positioning_metrics([])
        self.assertEqual(empty_agg["dps_active_pct"], 0.0)
        self.assertEqual(empty_agg["concave_arc_width"], 0.0)

    def test_markdown_table_and_aggregate_report_summary(self) -> None:
        sample_scens = [
            {
                "id": "sc2-kit-k03-zvp-hydra-roach-concave-vs-chargelot-archon",
                "race": "Zerg",
                "tier": "canonical",
                "category": "kiting-concave",
                "winner": "Mothman",
                "win_type": "ko",
                "p1_lost_val": 500.0,
                "p2_lost_val": 1500.0,
                "trade_ratio": 3.0,
                "mothman_attack_unit_cmds": 120,
                "mothman_move_unit_cmds": 30,
                "mothman_spell_unit_cmds": 0,
                "concave_arc_width": 8.4,
                "role_inversion_pct": 0.0,
                "anti_splash_clump_score": 0.85,
                "dps_active_pct": 88.5,
            },
            {
                "id": "sc2-real-t02-tank-marine-vs-roach-ling",
                "race": "Terran",
                "tier": "canonical",
                "category": "kiting-concave",
                "winner": "Mothman",
                "win_type": "ko",
                "p1_lost_val": 400.0,
                "p2_lost_val": 800.0,
                "trade_ratio": 2.0,
                "mothman_attack_unit_cmds": 80,
                "mothman_move_unit_cmds": 20,
                "mothman_spell_unit_cmds": 2,
                "concave_arc_width": 5.6,
                "role_inversion_pct": 10.0,
                "anti_splash_clump_score": 0.0,
                "dps_active_pct": 75.5,
            },
        ]
        md = self.arena.format_positioning_markdown_table(sample_scens)
        self.assertIn("Arc Width", md)
        self.assertIn("8.40t", md)
        self.assertIn("10.0%", md)

        args = argparse.Namespace(map="PersephoneAIE_v4.SC2Map")
        rep = self.arena._build_aggregate_report(args, sample_scens, sc2_wall_ms=1000.0, opp_mode="dummy")
        s = rep["summary"]
        self.assertAlmostEqual(s["avg_concave_arc_width"], 7.0, places=2)
        self.assertAlmostEqual(s["avg_role_inversion_pct"], 5.0, places=1)
        self.assertAlmostEqual(s["avg_anti_splash_clump_score"], 0.42, places=2)
        self.assertAlmostEqual(s["avg_dps_active_pct"], 82.0, places=1)
        cat_s = s["by_category"]["kiting-concave"]
        self.assertAlmostEqual(cat_s["avg_concave_arc_width"], 7.0, places=2)
        self.assertAlmostEqual(cat_s["avg_role_inversion_pct"], 5.0, places=1)

    def test_mining_after_evacuation_requires_an_active_order(self):
        arena = self.arena
        state = dict(econ_idle_since={}, max_idle_cargo_loops=0, econ_start_workers=5,
                     econ_worker_mining_ticks=0, econ_worker_total_ticks=0)

        def miner(tag, orders, buffs=(271,)):
            u = _mk_proto_unit(arena.UNIT_IDS["drone"], 40, 40, order_abs=orders)
            u.tag, u.buff_ids = tag, buffs
            return u

        workers = [miner(1, []), miner(2, [16, 3666]), miner(3, [3667]),
                   miner(4, [1183], ()), miner(5, [], (273,))]
        arena.sample_mining(state, workers, 200)
        arena.sample_mining(state, workers, 232)
        self.assertEqual(state["econ_idle_since"], {1: 200})
        self.assertEqual(state["max_idle_cargo_loops"], 32)
        self.assertEqual(state["econ_worker_mining_ticks"], 4)
        self.assertEqual(state["econ_worker_total_ticks"], 10)
        arena.sample_mining(state, [miner(1, [1184]), miner(2, [], (272,))], 244)
        self.assertEqual(state["econ_idle_since"], {2: 244})
        self.assertEqual(state["econ_worker_mining_ticks"], 5)
        arena.sample_mining(state, [], 300)
        arena.sample_mining(state, [miner(2, [])], 380)
        self.assertEqual(state["econ_idle_since"], {2: 380})
        self.assertEqual(state["max_idle_cargo_loops"], 32)

    def test_evacuated_workers_are_alive_outside_the_starting_area(self):
        arena = self.arena
        state = dict(arena_cx=40, arena_cy=40, orig_th_tags=set(),
                     p1_starter_bldg_tags=set(), econ_seen_worker_tags=set())

        def worker(tag, y):
            unit = _mk_proto_unit(arena.UNIT_IDS["scv"], 40, y)
            unit.tag, unit.alliance, unit.display_type = tag, 1, 1
            return unit

        group = [worker(i, 41) for i in range(16)]
        seen = state["econ_seen_worker_tags"]
        seen.update(u.tag for u in arena.defending_units(group, state, True, True))
        survivors = [worker(i, 82) for i in range(7, 16)]
        units = survivors + [worker(99, 82)]
        live = arena.defending_units(units, state, True, True)
        self.assertEqual(live, survivors)
        self.assertEqual(len(seen - {u.tag for u in live}), 7)
        self.assertEqual(arena.units_total_value(group) - arena.units_total_value(live), 350)
        self.assertEqual(arena.defending_units(units, state, True, False), [])
        # A combat drill has no economy ledger. Only follow starting tags.
        state["start_hp"] = {u.tag: 45 for u in group}
        combat = arena.defending_units(units, state, True, False)
        self.assertEqual(combat, survivors)
        self.assertEqual(arena.units_total_value(group) - arena.units_total_value(combat), 350)
        self.assertEqual(arena.defending_units(units, state, False, False), [])
        self.assertEqual(arena.defending_units(units, state, False, True), [])
        seen.clear()
        self.assertEqual(arena.defending_units(units, state, True, True), [])

    def test_mineral_cover_survives_snapping_and_checks_observed_units(self):
        arena = self.arena
        specs = arena.load_scenarios(str(SCENARIOS_JSON), REPO_ROOT)
        near = next(s for s in specs if s.turret_cover == "mineral-line")
        far = next(s for s in specs if s.turret_cover == "distant")
        # Positions from target 31. Only the buildability mask is synthetic.
        patches = [(142, 27.5), (143, 26.5), (145, 27.5), (148, 28.5),
                   (149, 29.5), (149, 31.5), (150, 32.5), (149, 33.5)]
        air = [_mk_proto_unit(55, 139, y) for y in (22, 23)]

        def observed(tower, spec=near, enemies=air):
            return arena.observed_turret_cover(spec, [_mk_proto_unit(23, *tower)], enemies, patches)

        self.assertFalse(observed((151, 34))["turret_cover_valid"])
        self.assertTrue(observed((154, 41), far)["turret_cover_valid"])
        self.assertFalse(observed((141, 29), far)["turret_cover_valid"])
        self.assertFalse(observed((141, 29), enemies=air[:1])["turret_cover_valid"])
        self.assertFalse(observed((141, 29), enemies=air[:1] + [_mk_proto_unit(55, 131, 27)])["turret_cover_valid"])
        self.assertFalse(arena.observed_turret_cover(near, [], air, patches)["turret_cover_valid"])
        self.assertFalse(arena.turret_covers("distant", (154, 41), [], patches))
        self.assertFalse(arena.turret_covers("mineral-line", (141, 29), [(139, 23)], []))
        analyzer = arena.MapTerrainAnalyzer.__new__(arena.MapTerrainAnalyzer)
        analyzer.is_buildable = lambda x, y, margin: (x, y) != (141, 29)
        def accepts(x, y):
            return observed((x, y))["turret_cover_valid"]

        tower = analyzer.snap_buildable_footprint(145, 34, accepts=accepts)
        self.assertTrue(accepts(*tower))
        record = dict(observed(tower), turret_cover=near.turret_cover)
        stream = arena.format_stream_jsonl_record(record)
        self.assertTrue(all(stream[k] == v for k, v in record.items()))
        self.assertEqual(stream["mineral_patches"], 8)
        self.assertGreaterEqual(stream["covered_patches"], 4)
        self.assertEqual(stream["banshee_xy"], [(139, 22), (139, 23)])
        self.assertFalse(accepts(*analyzer.snap_buildable_footprint(145, 34, accepts=accepts, max_rad=1)))
        self.assertEqual(arena.observed_turret_cover(specs[0], [], [], []), {})

    def _focus_spawn(self, entries, offset):
        units = []
        for name, count, x, y in entries:
            for _ in range(count):
                u = _mk_proto_unit(self.arena.UNIT_IDS[name], x, y)
                u.tag = offset + len(units)
                u.radius = 0.5
                u.health = 100
                u.shield = 0
                units.append(u)
        return units

    def test_queen_focus_counts_stalkers_and_colossus_at_different_ranges(self):
        a = self.arena
        specs = {s.id: s for s in a.load_scenarios(str(SCENARIOS_JSON), REPO_ROOT)}
        far = specs["sc2-focus-zvp-colossus-distant"]
        close = specs["sc2-focus-zvp-colossus-close"]
        self.assertEqual(a.validate_scenarios([far, close]), [])
        self.assertEqual(far.p1_units, close.p1_units)
        self.assertEqual(far.p2_units[:-1], close.p2_units[:-1])
        ours = self._focus_spawn(far.p1_units, 10)
        for spec, count in ((far, 0), (close, 2)):
            enemies = self._focus_spawn(spec.p2_units, 20)
            visible = {u.tag for u in enemies}
            evidence = a.FocusEvidence(spec, ours, enemies, visible)
            self.assertTrue(evidence.valid)
            self.assertEqual(evidence.setup["guard_reach"], 2)
            self.assertEqual(evidence.setup["target_reach"], count)
            self.assertFalse(a.FocusEvidence(spec, ours, enemies, visible - {enemies[-1].tag}).valid)
            for guard in enemies[:-1]:
                guard.pos.x = enemies[-1].pos.x
            self.assertFalse(a.FocusEvidence(spec, ours, enemies, visible).valid)

    def test_queen_positioning_uses_arena_patch_air_range(self):
        a = self.arena
        queen = _mk_proto_unit(126, 0, 0)
        for uid, expected in ((74, 0), (4, 1), (112, 1)):
            enemy = _mk_proto_unit(uid, 9.5, 0)
            metrics = a.compute_positioning_frame_metrics([queen], [enemy])
            self.assertEqual(metrics["dps_eligible"], expected)

    def test_focus_uses_observed_geometry_and_tracks_tags_across_burrow(self):
        a = self.arena
        specs = a.load_scenarios(str(SCENARIOS_JSON), REPO_ROOT)
        far, close = [s for s in specs if s.focus_check and s.focus_check["target"] == "widow-mine"]
        self.assertTrue(far.use_main_base and close.use_main_base)
        self.assertEqual(far.p1_units, close.p1_units)
        self.assertEqual(far.p2_units[:-1], close.p2_units[:-1])
        self.assertEqual(a.validate_scenarios([far, close]), [])
        self.assertTrue(all(a._needs_isolated_batch(s) for s in (far, close)))

        ours = self._focus_spawn(far.p1_units, 10)
        theirs = self._focus_spawn(far.p2_units, 20)
        visible = {u.tag for u in theirs}
        def start(spec, enemies=theirs, tags=visible):
            return a.FocusEvidence(spec, ours, enemies, tags)

        self.assertTrue(start(close, self._focus_spawn(close.p2_units, 20)).valid)
        self.assertFalse(start(close).valid)
        self.assertFalse(start(far, theirs[:-1]).valid)
        self.assertFalse(start(far, tags=visible - {theirs[-1].tag}).valid)
        ev = start(far)
        self.assertTrue(ev.valid)
        ev.observe(0, ours)
        ours[0].orders = [types.SimpleNamespace(ability_id=23, target_unit_tag=20)]
        ours[0].weapon_cooldown = 12
        ev.observe(4, ours)
        ev.observe(4, ours)
        theirs[-1].unit_type = a.UNIT_IDS["widow-mine-burrowed"]
        ours[1].weapon_cooldown = 8
        ev.observe(8, ours[1:])
        row = ev.report(theirs[1:])
        stats = row["focus"]
        self.assertEqual(stats["first_target"], "marine")
        self.assertEqual(stats["first_loss_loop"], 8)
        self.assertEqual(stats["before_loss"], 1)
        self.assertEqual(stats["cooldown_rises"], 2)
        self.assertEqual(stats["survivors"], 2)
        self.assertEqual(stats["guards_lost"], 1)
        self.assertFalse(stats["cleared"])
        self.assertTrue(ev.report(theirs[:-1])["focus"]["cleared"])
        ev.observe(12, ours[1:], [theirs[-1].tag])
        self.assertTrue(ev.report(theirs)["focus"]["cleared"])
        self.assertFalse(ev.report(None)["focus_valid"])
        self.assertEqual(a.format_stream_jsonl_record(row)["focus"], stats)
        far.focus_check["target_reach"] = 4
        self.assertTrue(a.validate_scenarios([far]))

    def test_structure_raid_requires_one_unambiguous_target(self):
        a = self.arena
        case = a.SkirmishSpec(
            "raid", "Protoss", "Zerg", "Hold the Core",
            [("cybernetics-core", 1, 0, 0), ("zealot", 1, 4, 4)],
            [("zergling", 4, -5, -3)], p2_raid_target="cybernetics-core",
        )
        self.assertFalse(a.validate_scenarios([case]))
        self.assertTrue(a._needs_isolated_batch(case))
        case.p1_shields = {"zealot": 35}
        self.assertFalse(a.validate_scenarios([case]))
        for invalid in ({"probe": 35}, {"zealot": 0}, {"zealot": -1}, {"zealot": True}, {"zealot": float("nan")}):
            case.p1_shields = invalid
            self.assertTrue(a.validate_scenarios([case]))
        case.p1_shields = {}
        case.p2_units.append(("roach", 1, -5, -1))
        self.assertTrue(a.validate_scenarios([case]))
        case.p2_units.pop()
        for invalid in ("pylon", "zealot", None):
            case.p2_raid_target = invalid
            self.assertTrue(a.validate_scenarios([case]))
        case.p2_raid_target = "cybernetics-core"
        case.p1_units.append(("cybernetics-core", 1, 5, 0))
        self.assertTrue(a.validate_scenarios([case]))

    def test_breach_contact_tracks_facing_orders_and_walkable_exits(self):
        a = self.arena

        def unit(kind, tag, x, y):
            return types.SimpleNamespace(
                unit_type=a.UNIT_IDS[kind], tag=tag, health=30, shield=5,
                pos=types.SimpleNamespace(x=x, y=y), weapon_cooldown=4, facing=0.75, orders=[],
            )

        guard = unit("zealot", 21, 1.5, 2.5)
        enemy = unit("zergling", 23, 4.5, 2.5)
        guard.orders = [types.SimpleNamespace(ability_id=23, target_unit_tag=23, HasField=lambda _: False)]
        battery = unit("shield-battery", 26, 3, 2)
        contact = a.breach_contact([guard, battery], [enemy], 1, 1)
        self.assertEqual(contact["defenders"], [[73, 0.5, 1.5, 35, 4, 0.75, 23, [3.5, 1.5]]])
        # A single row of traversable tiles. The guard is mobile, a battery is not.
        terrain = types.SimpleNamespace(is_pathable=lambda x, y, margin: y == 2 and 0 <= x <= 5)
        args = (contact, ["run", 0.5, 1.5], 1, 1)
        self.assertEqual(a.breach_routes(terrain, [guard], *args), [True])
        self.assertEqual(a.breach_routes(terrain, [guard, battery], *args), [False])

    def test_breach_reinforcements_need_original_map_and_valid_time(self):
        a = self.arena
        spec = a.SkirmishSpec(
            "wave", "Protoss", "Zerg", "Wave",
            [("pylon", 1, 0, 0), ("zealot", 1, 0, 2), ("stalker", 1, 2, 2),
             ("nexus", 1, -40.5, -24.5)], [("zergling", 1, -6, 0)],
            p2_breach=["attack", 6, 0], allow_macro=True, home_workers=True,
            breach_arrivals=[[12, -12, 0], [12, -12, 1]], breach_anchor=[104, 136],
        )
        self.assertFalse(a.validate_scenarios([spec]))
        self.assertEqual(a.warmup_workers(spec), [])
        spec.breach_mining = "false"
        self.assertTrue(a.validate_scenarios([spec]))
        spec.breach_mining = True
        self.assertFalse(a.validate_scenarios([spec]))
        self.assertEqual(a.warmup_workers(spec), [("probe", 8, -4, 0)])
        self.assertEqual(a.mining_warmup_loops(spec), 8)
        self.assertEqual(a.breach_order(spec.p2_breach, [], 104, 136), (23, (110, 136)))
        spec.breach_anchor = None
        self.assertTrue(a.validate_scenarios([spec]))
        spec.breach_anchor = [104, 136]
        for bad in ([[0, 1, 1]], [[13, 0, 1]], [[spec.max_loops, 1, 0]], [[12, float("nan"), 0]]):
            spec.breach_arrivals = bad
            self.assertTrue(a.validate_scenarios([spec]))

    def test_breach_path_uses_only_visible_targets_and_counts_unique_crossings(self):
        a = self.arena
        spec = a.SkirmishSpec(
            "approach", "Protoss", "Zerg", "Approach",
            [("pylon", 1, 0, 0), ("zealot", 1, 0, 2)], [("zergling", 1, -6, 0)],
            p2_breach=["fight", -8, 0], allow_macro=True, home_workers=True,
        )
        self.assertFalse(a.validate_scenarios([spec]))
        guard = _mk_proto_unit(a.UNIT_IDS["zealot"], 10, 22)
        guard.tag, guard.health, guard.shield = 10, 80, 20
        ling = _mk_proto_unit(a.UNIT_IDS["zergling"], 15, 20)
        ling.tag = 11
        route = spec.p2_breach
        self.assertEqual(a.breach_order(route, [], 10, 20), (16, (2, 20)))
        self.assertEqual(a.breach_order(route, [guard], 10, 20), (23, 10))
        self.assertEqual(a.breach_order(["run", -8, 0], [guard], 10, 20), (16, (2, 20)))
        evidence = {"spawn": {"10": {}}}
        for loop, x in enumerate((15, 8, 7, 8, 6)):
            ling.pos.x = x
            a.observe_breach(route, [guard], [ling], evidence, loop * 4, 10, 20)
        self.assertEqual(evidence["guard_hp"], 100)
        a.observe_breach(route, [], [], evidence, 20, 10, 20)
        self.assertEqual(evidence["guard_lost"], 20)
        self.assertEqual(evidence["crossings"], {"11": 8})
        self.assertEqual(evidence["remaining"], 0)
        for bad in ([], ["run", 0, 0], ["unknown", 8, 0], ["fight", 9, True], ["run", float("nan"), 6]):
            spec.p2_breach = bad
            self.assertTrue(a.validate_scenarios([spec]))
        spec.p2_breach = ["run", 25, 10]
        self.assertTrue(a.validate_scenarios([spec]))
        spec.breach_anchor = [90, 115]
        spec.breach_hold = True
        self.assertFalse(a.validate_scenarios([spec]))
        for bad in (None, [], [1.5, 3], [1, -3], [True, 2], [1, float("inf")]):
            spec.breach_anchor = bad
            self.assertTrue(a.validate_scenarios([spec]), bad)
        spec.breach_anchor, spec.breach_hold = None, False
        spec.p2_breach, spec.p2_raid_target = route, "pylon"
        self.assertTrue(a.validate_scenarios([spec]))

    def test_reinforcement_requires_one_guard_and_an_observable_arrival(self):
        a = self.arena
        spec = a.SkirmishSpec(
            "raid", "Protoss", "Zerg", "Relief",
            [("cybernetics-core", 1, -5, 0), ("pylon", 1, 0, 0)],
            [("zergling", 2, -6, 0), ("zergling", 1, 1, 0)],
            p2_raid_target="cybernetics-core", p2_raid_secondary="pylon",
            allow_macro=True, home_workers=True, max_loops=672, p1_reinforce_loop=420,
        )
        self.assertTrue(a.validate_scenarios([spec]))
        spec.p1_units.append(("zealot", 1, 2, 2))
        self.assertFalse(a.validate_scenarios([spec]))
        spec.p2_raid_pairs = [[40, 10, 1.5], [240, 12, 2]]
        self.assertFalse(a.validate_scenarios([spec]))
        for invalid in (None, [40], [[41, 10, 1]], [[40, 10, 1], [40, 0, 1]], [[240, 30, 2]]):
            spec.p2_raid_pairs = invalid
            self.assertTrue(a.validate_scenarios([spec]), invalid)
        spec.p2_raid_pairs = []
        for invalid in (True, 420.0, 188, 421, 672):
            spec.p1_reinforce_loop = invalid
            self.assertTrue(a.validate_scenarios([spec]), invalid)

    def test_split_raid_keeps_groups_separate_through_contact_and_losses(self):
        a = self.arena
        spec = a.SkirmishSpec(
            "raid", "Protoss", "Zerg", "Two groups",
            [("cybernetics-core", 1, -5, 0), ("pylon", 1, 0, 0), ("pylon", 1, 5, 0)],
            [("zergling", 2, -6, 0), ("zergling", 1, 1, 0)],
            p2_raid_target="cybernetics-core", p2_raid_secondary="pylon",
        )
        self.assertFalse(a.validate_scenarios([spec]))
        spec.home_workers = True
        self.assertTrue(a.validate_scenarios([spec]))
        spec.allow_macro = True
        self.assertFalse(a.validate_scenarios([spec]))
        spec.p2_raid_secondary = "cybernetics-core"
        self.assertTrue(a.validate_scenarios([spec]))
        spec.p2_raid_secondary = "pylon"

        def unit(kind, tag, x):
            u = _mk_proto_unit(a.UNIT_IDS[kind], x, 0)
            u.tag, u.radius, u.is_flying = tag, 0.5, False
            return u

        first, other = unit("pylon", 5, 0), unit("pylon", 6, 5)
        core, guard = unit("cybernetics-core", 7, -5), unit("zealot", 8, 2)
        pack = [unit("zergling", 1, -6), unit("zergling", 2, -7), unit("zergling", 3, 1)]
        log = {}
        def orders(pack, visible, tick):
            return list(a.split_raid_orders(spec, pack, visible, [], log, tick))

        self.assertEqual(orders(pack, [other, core, first], 0), [([1, 2], 7), ([3], 5)])
        self.assertNotIn("attack_loop", log)
        for u in pack:
            u.orders = [types.SimpleNamespace(ability_id=23, target_unit_tag=5 if u.tag == 3 else 7)]
        self.assertEqual(orders(pack, [first, guard, core], 4), [([1, 2], 7), ([3], 8)])
        self.assertEqual(log["group_attack_loop"], 4)
        self.assertEqual(log["secondary"]["contact_loop"], 4)
        self.assertNotIn("contact_loop", log)
        pack[1].pos.x = 1
        self.assertEqual(orders(pack[1:], [other, core], 8), [([2], 7)])
        self.assertFalse(orders(pack, [], 12))
        spec.p2_raid_pairs = [[40, 10, 1]]
        orders(pack, [first, core], 16)
        self.assertEqual(orders(pack, [], 20), [([1, 2], (-5, 0)), ([3], (0, 0))])
        self.assertEqual(log["return_loop"], 20)
        log["pairs"] = [{"requested": 40}]
        new = [unit("zergling", 9, 10), unit("zergling", 10, 10)]
        a.observe_raid_pair(pack + new, log, 40)
        self.assertEqual(log["pairs"][0]["tags"], [9, 10])
        self.assertEqual(orders(pack + new, [], 44)[0], ([1, 2, 9, 10], (-5, 0)))
        log["pairs"].append({"requested": 80})
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            a.observe_raid_pair(pack + new, log, 80)

    def test_worker_drills_outlast_debug_casualties_even_after_delayed_clear(self):
        ready = self.arena.duel_setup_ready
        for mode in ("fights", "p2_breach", "p2_raid_secondary"):
            spec = types.SimpleNamespace(home_workers=True, two_base_setup_loop=0, mining_setup_loop=0, p1_natural_units=[],
                                         p2_natural_withdraw=False, fights=[], p2_breach=None)
            setattr(spec, mode, True)
            state = {"phase_start_loop": 4, "p2_clear_ok": True}
            self.assertFalse(ready(spec, state, 8, []))
            self.assertFalse(ready(spec, state, 28, []))
            self.assertTrue(ready(spec, state, 68, []))
            self.assertFalse(ready(spec, state, 72, [object()]))
            self.assertFalse(ready(spec, state, 76, []))
            self.assertFalse(ready(spec, state, 124, []))
            self.assertTrue(ready(spec, state, 125, []))
            state["p2_clear_ok"] = False
            self.assertFalse(ready(spec, state, 126, []))

    def test_combat_only_keeps_existing_setup_timing(self):
        state = {"phase_start_loop": 4, "p2_clear_ok": True}
        spec = types.SimpleNamespace(home_workers=False, two_base_setup_loop=0, mining_setup_loop=0, p1_natural_units=[],
                                     p2_natural_withdraw=False, fights=[1], p2_breach=None)
        self.assertFalse(self.arena.duel_setup_ready(spec, state, 16, []))
        self.assertTrue(self.arena.duel_setup_ready(spec, state, 20, []))
        spec.two_base_setup_loop = 120
        self.assertFalse(self.arena.duel_setup_ready(spec, state, 100, []))

    def test_split_raid_tracks_order_changes_and_income_without_counting_the_bank(self):
        a = self.arena
        guard = _mk_proto_unit(a.UNIT_IDS["zealot"], 1, 3)
        guard.tag, guard.alliance = 12, 1
        guard.health, guard.shield = 100, 50
        worker = _mk_proto_unit(a.UNIT_IDS["probe"], 1, 5)
        worker.tag, worker.alliance = 13, 1
        state = types.SimpleNamespace
        score = state(collected_minerals=75)
        obs = state(raw_data=state(units=[guard, worker]), score=state(score_details=score))
        log = {"target_tag": 10}
        core = _mk_proto_unit(a.UNIT_IDS["cybernetics-core"], 4, 0)
        core.tag, core.alliance, core.health, core.shield = 10, 1, 55, 0
        obs.raw_data.units.append(core)
        a.observe_split_raid(obs, log, 0)
        self.assertNotIn("lost_at", log)
        obs.raw_data.units.pop()
        guard.orders = [state(ability_id=23, target_unit_tag=24, HasField=lambda _: False)]
        self.assertNotIn("first_mining_loop", log["economy"])
        worker.orders = [state(ability_id=3666)]
        a.observe_split_raid(obs, log, 4)
        self.assertNotIn("first_income_loop", log["economy"])
        guard.orders.append(state(ability_id=18))
        a.observe_split_raid(obs, log, 8)
        a.observe_split_raid(obs, log, 12)
        guard.orders.pop()
        score.collected_minerals = 85
        a.observe_split_raid(obs, log, 180)
        guard.orders = [state(ability_id=16, target_unit_tag=0, HasField=lambda _: True,
                              target_world_space_pos=state(x=8, y=9))]
        score.collected_minerals = 160
        a.observe_split_raid(obs, log, 448)
        self.assertEqual(log["economy"]["mining_start"], 0)
        self.assertEqual(log["economy"]["first_mining_loop"], 4)
        self.assertEqual(log["economy"]["first_income_loop"], 180)
        self.assertEqual(log["economy"]["mined_at_8s"], 10)
        self.assertEqual(log["economy"]["mined"], 85)
        self.assertEqual(log["final_hp_shield"], 0)
        self.assertEqual(log["lost_at"], 4)
        changes = log["defender_orders"]["12"]
        self.assertEqual([c["elapsed"] for c in changes], [0, 4, 8, 180, 448])
        self.assertEqual([c["queued"] for c in changes], [[], [], [18], [], []])
        self.assertEqual(changes[1]["command"], changes[3]["command"])
        self.assertEqual(changes[-1]["command"], [16, 0, [8, 9]])

    def test_split_raid_reinforcement_needs_a_new_tag_and_accounts_for_its_value(self):
        a = self.arena
        def guard(tag):
            unit = _mk_proto_unit(a.UNIT_IDS["zealot"], 3, 5)
            unit.tag, unit.alliance = tag, 1
            unit.health, unit.shield = 100, 50
            return unit

        units = [guard(1)]
        obs = types.SimpleNamespace(raw_data=types.SimpleNamespace(units=units))
        log = {"spawn": {"1": {"x": 3, "y": 5}}, "final_hp_shield": 72}
        self.assertIsNone(a.reinforce_raid(obs, log, 412, 420))
        self.assertEqual(a.reinforce_raid(obs, log, 416, 420), log["spawn"]["1"])
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            a.reinforce_raid(obs, log, 420, 420)
        units[0].weapon_cooldown = 12
        units.append(guard(2))
        a.reinforce_raid(obs, log, 420, 420)
        self.assertEqual(log["relief"]["value"], 100)
        self.assertEqual(log["relief"]["core_at_arrival"], 72)
        units[0].weapon_cooldown = 8
        units[1].weapon_cooldown = 16
        a.reinforce_raid(obs, log, 424, 420)
        units[0].weapon_cooldown = 4
        units[1].weapon_cooldown = 12
        a.reinforce_raid(obs, log, 428, 420)
        units.pop(0)
        log["final_hp_shield"] = 0
        a.reinforce_raid(obs, log, 432, 420)
        cycles = log["relief"]["cycles"]
        self.assertEqual(cycles["first"]["starts"], [])
        self.assertEqual(cycles["first"]["absent"], 432)
        self.assertEqual(cycles["second"]["starts"], [424])
        self.assertTrue(log["relief"]["guard_at_arrival"])
        self.assertFalse(log["relief"]["original_alive"])
        self.assertTrue(log["relief"]["reinforcement_alive"])

    def test_zergling_raid_uses_visible_building_then_defender_in_contact(self):
        a = self.arena
        core = _mk_proto_unit(a.UNIT_IDS["cybernetics-core"], 1, 3)
        core.tag = 23
        guard = _mk_proto_unit(a.UNIT_IDS["zealot"], 8, 0)
        guard.is_flying, guard.radius = False, 0.5
        ling = _mk_proto_unit(a.UNIT_IDS["zergling"], 0, 0)
        ling.radius = 0.375
        evidence = {}

        def choose(loop, seen):
            return a.raid_targets("cybernetics-core", [ling], seen, [], evidence, loop)

        self.assertEqual(choose(0, [guard]), [])
        self.assertEqual(choose(4, [guard, core]), [core])
        self.assertEqual(evidence, {})
        ling.orders = [types.SimpleNamespace(ability_id=23, target_unit_tag=23)]
        self.assertEqual(choose(8, [guard, core]), [core])
        guard.pos.x = 1
        self.assertEqual(choose(12, [guard, core]), [guard])
        guard.pos.x = 8
        self.assertEqual(choose(16, [guard, core]), [core])
        self.assertEqual(evidence, {"attack_loop": 8, "contact_loop": 12})
        self.assertEqual(a.format_stream_jsonl_record({"raid_orders": evidence})["raid_orders"], evidence)

    def test_home_breach_defaults_to_mining_with_an_explicit_idle_control(self):
        a = self.arena
        import tempfile
        base = dict(id="wall", our_race="Protoss", enemy_race="Zerg", description="Drill",
                    p1_units=[["pylon", 1, 0, 0], ["zealot", 1, 0, 2]],
                    p2_units=[["zergling", 1, -6, 0]], home_workers=True,
                    allow_macro=True, p2_breach=["run", 6, 0])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "wall.json"
            path.write_text(json.dumps(dict(schema_version=3, scenarios=[
                base, dict(base, id="idle", breach_mining=False)])))
            normal, idle = a.load_scenarios(str(path), REPO_ROOT)
        self.assertEqual(a.warmup_workers(normal), [("probe", 8, -4, 0)])
        self.assertFalse(a.warmup_workers(idle))

    def test_parallel_production_starts_with_miners_outside_the_combat_teams(self):
        a = self.arena
        path = ARENA_SCRIPT.parent / "eval-loop/production_fights.json"
        for case in a.load_scenarios(str(path), REPO_ROOT):
            self.assertTrue(case.home_workers)
            self.assertEqual(a.warmup_workers(case), [("scv", 16, -4, 0)])
            self.assertEqual(a.mining_warmup_loops(case), 8)
            self.assertFalse(any(a.UNIT_IDS[u] in a.WORKER_IDS for u, *_ in case.p1_units))

    def test_mining_alone_cannot_win_while_the_undefended_hall_is_falling(self):
        a = self.arena
        state = {"p1_orig_th_tag": 7}
        hall = types.SimpleNamespace(tag=7, alliance=1, health=1000, shield=500)
        raw = types.SimpleNamespace(units=[hall], event=types.SimpleNamespace(dead_units=[]))
        def sample(loop):
            a.sample_defended_hall(state, types.SimpleNamespace(raw_data=raw, game_loop=loop))
            return state["defended_hall"]
        worker = _mk_proto_unit(84, 0, 0)
        stalker = _mk_proto_unit(74, 3, 0)
        self.assertEqual(a.hall_defense_status(None, [], []), "unobserved")
        self.assertEqual(sample(100)["initial"], 1500)
        hall.shield = 400
        row = sample(104)
        self.assertEqual(row["last_damage"], 104)
        self.assertEqual(a.hall_defense_status(row, [worker], [stalker]), "undefended_under_fire")
        self.assertEqual(a.hall_defense_status(row, [worker, stalker], [stalker]), "standing")
        self.assertEqual(a.hall_defense_status(row, [worker], []), "standing")
        self.assertEqual(a.hall_defense_status(sample(152), [worker], [stalker]), "standing")
        raw.units = []
        self.assertEqual(sample(156)["remaining"], 1400)
        raw.event.dead_units = [7]
        self.assertEqual(a.hall_defense_status(sample(160), [worker], []), "destroyed")

    def test_mining_line_verifies_local_resources_and_worker_orders(self):
        a = self.arena
        def unit(tag, kind, side=3, target=None):
            return types.SimpleNamespace(tag=tag, unit_type=kind, alliance=side,
                mineral_contents=1000, buff_ids=[], pos=types.SimpleNamespace(x=45, y=50),
                orders=[] if target is None else [types.SimpleNamespace(ability_id=3666, target_unit_tag=target)])
        raw = [unit(t, 341) for t in range(1, 9)] + [unit(9, 342), unit(10, 342), unit(11, 59, 1)]
        raw += [unit(12, 84, 1, 1), unit(13, 84, 1, 0), unit(14, 45, 4, 2)]
        raw[-2].buff_ids = [271]
        obs = types.SimpleNamespace(raw_data=types.SimpleNamespace(units=raw), game_loop=88)
        line = a.mining_line_start(obs, (50, 50), 2)
        self.assertTrue(line["standard"] and line["all_mining"])
        self.assertEqual((line["workers"], line["carrying"]), (2, 1))
        stream = a.format_stream_jsonl_record(dict(start_loop=88, mining_line=line))
        self.assertEqual(stream["start_loop"], stream["mining_line"]["loop"])
        # Preserve differing loop numbers so consumers can reject stale observations.
        stale = a.format_stream_jsonl_record(dict(start_loop=92, mining_line=line))
        self.assertEqual((stale["start_loop"], stale["mining_line"]["loop"]), (92, 88))

        carrier = raw[-2]
        carrier.orders[0].ability_id = 299
        for target, expected in ((0, True), (55, False), (11, True)):
            carrier.orders[0].target_unit_tag = target
            self.assertEqual(a.mining_line_start(obs, (50, 50), 2)["all_mining"], expected)
        carrier.buff_ids = []
        self.assertFalse(a.mining_line_start(obs, (50, 50), 2)["all_mining"])
        carrier.buff_ids = [271]
        raw[8].pos.x = 25
        raw[-3].orders[0].target_unit_tag = 55
        line = a.mining_line_start(obs, (50, 50), 2)
        self.assertFalse(line["standard"])
        self.assertEqual(line["mining"], 1)
        self.assertFalse(line["all_mining"])
        self.assertIsNone(a.mining_line_start(obs, None, 2))

    def test_worker_exits_preserve_mining_until_release_and_verify_both_groups(self):
        a = self.arena
        cases = a.load_scenarios(str(ARENA_SCRIPT.parent / "eval-loop/baneling_screen.json"), REPO_ROOT)
        self.assertFalse(a.validate_scenarios(cases))
        workers = [s for s in cases if any(a.UNIT_IDS[u] in a.WORKER_IDS for u, *_ in s.p2_units)]
        self.assertGreater(sum(s.use_p2_main_base for s in workers), len(workers) / 2)
        drill = next(s for s in workers if s.id == "line-zealot-split")
        self.assertTrue(a._needs_isolated_batch(drill))
        state = dict(drill.p2_worker_exit, after=20)
        site = a.build_site_from_mineral_positions((50, 50), [(50, 45)])
        units = [types.SimpleNamespace(tag=t, pos=types.SimpleNamespace(x=x, y=45))
                 for t, x in [(1, 52), (2, 48), (3, 49), (4, 51)]]
        self.assertFalse(a.worker_exit_orders(state, 16, units, site))
        self.assertFalse(a.worker_exit_report(state, 4)["confirmed"])
        orders = a.worker_exit_orders(state, 20, units, site)
        self.assertEqual([o["tags"] for o in orders], [[1, 4], [3, 2]])
        self.assertEqual([o["target"] for o in orders], [[57, 56], [43, 56]])
        for order in orders:
            order["result"] = 1
        self.assertFalse(a.worker_exit_report(state, 4)["confirmed"])
        for u in units:
            u.pos.y += 1
        self.assertFalse(a.worker_exit_orders(state, 24, units, site))
        self.assertTrue(a.worker_exit_report(state, 4)["confirmed"])
        for unit in units:
            unit.orders = [types.SimpleNamespace(ability_id=3666)]
        self.assertFalse(a.worker_exit_orders(state, state["resume"], units, site))
        self.assertEqual(state["mining_again"], len(units))
        orders[0]["result"] = 2
        self.assertFalse(a.worker_exit_report(state, 4)["confirmed"])
        for invalid in [0, {}, {"after": True, "resume": 24, "targets": [[1, 0]]},
                        {"after": 0, "resume": 24, "targets": [[1, 0], [1, 0]]},
                        {"after": 0, "resume": 24, "targets": [[0, 100]]}]:
            drill.p2_worker_exit = invalid
            self.assertTrue(a.validate_scenarios([drill]))

    def test_feint_measures_withdrawal_then_releases_units_to_attack_probes(self):
        a = self.arena
        specs = a.load_scenarios(str(SCENARIOS_JSON), REPO_ROOT)
        drill, = [s for s in specs if s.p2_feint_loops]
        control, = [s for s in specs if s.p2_feint_loops == 0]
        self.assertEqual(drill.p1_units, control.p1_units)
        self.assertEqual(drill.p2_units, control.p2_units)
        self.assertEqual(drill.p2_upgrades, control.p2_upgrades)
        self.assertTrue(a._needs_isolated_batch(control))
        self.assertTrue(a._needs_isolated_batch(drill))
        site = a.build_site_from_mineral_positions((100, 100), [(100, 106)])

        def spawn(entries):
            return [_mk_proto_unit(a.UNIT_IDS[name], 100 + dy, 100 - dx)
                    for name, n, dx, dy in entries for _ in range(n)]

        ours, lings = spawn(drill.p1_units), spawn(drill.p2_units)
        cannon, = [u for u in ours if u.unit_type == a.UNIT_IDS["photon-cannon"]]
        cannon.is_powered = True

        def start(speed=True, dummy=True):
            return a.start_feint(drill, site, ours, lings, [66] if speed else [], dummy)

        state = start()
        direct = start()
        self.assertEqual(a.feint_destination(direct, 0, control.p2_feint_loops, lings, False), (100, 100))
        self.assertEqual(direct["feint"]["withdraw_orders"], 0)
        self.assertEqual(a.format_stream_jsonl_record(dict(direct, p2_feint_loops=0))["p2_feint_loops"], 0)
        self.assertTrue(state["feint_valid"])
        self.assertFalse(start(False)["feint_valid"])
        self.assertFalse(a.start_feint(drill, site, ours, lings, [89], True)["feint_valid"])
        live = {"ZerglingMovementSpeed": (166, 1253)}
        self.assertTrue(a.start_feint(drill, site, ours, lings, [166], True, live)["feint_valid"])
        self.assertFalse(a.start_feint(drill, site, ours, lings, [66], True, live)["feint_valid"])
        self.assertFalse(start(dummy=False)["feint_valid"])
        cannon.is_powered = False
        self.assertFalse(start()["feint_valid"])
        cannon.is_powered = True
        lings[0].pos.y = 86
        self.assertFalse(start()["feint_valid"])
        lings[0].pos.y = 83
        duration = drill.p2_feint_loops
        self.assertEqual(a.feint_destination(state, 0, duration, lings, True), (100, 77))
        for ling in lings:
            ling.pos.y = 78
        a.feint_destination(state, duration - 4, duration, lings, False)
        self.assertEqual(a.feint_destination(state, duration, duration, lings, False), (100, 100))
        lings[0].pos.y = 94
        self.assertIsNone(a.feint_destination(state, duration + 80, duration, lings, True))
        self.assertIsNone(a.feint_destination(state, duration + 84, duration, [], False))
        a.sample_feint_defenders(state, ours)
        zealot = next(u for u in ours if u.unit_type == a.UNIT_IDS["zealot"])
        zealot.pos.y = 83
        a.sample_feint_defenders(state, ours)
        self.assertEqual(state["feint"], {
            "ling_start": 17, "ling_peak": 22, "ling_return": 6, "zealot_peak": 11,
            "withdraw_orders": 2, "return_orders": 1,
        })
        stream = a.format_stream_jsonl_record(dict(state, p2_feint_loops=duration))
        self.assertEqual(stream["feint"], state["feint"])
        self.assertEqual(stream["feint_setup"]["lings"][0], (100, 83))
        drill.p2_feint_loops = drill.max_loops
        self.assertTrue(a.validate_scenarios([drill]))

    def test_arena_scenarios_schema_fast_core_and_single_spawn_flanks(self) -> None:
        raw = json.loads(SCENARIOS_JSON.read_text(encoding="utf-8"))
        specs = self.arena.load_scenarios(str(SCENARIOS_JSON), REPO_ROOT)
        errs = self.arena.validate_scenarios(specs)
        self.assertEqual(errs, [], f"Scenario validation errors: {errs}")
        self.assertEqual([s.id for s in specs], [s["id"] for s in raw["scenarios"]])
        self.assertEqual(len(specs), 327)
        egress = next(s for s in specs if s.id == "terran-raised-ramp-egress")
        self.assertIn(556, egress.expected_abilities)
        wall = next(s for s in specs if s.id == "sc2-pvz-m02-speedling-flood-incomplete-wall-hold")
        raid = next(s for s in specs if s.id == "sc2-pvz-m02b-speedling-wall-probe-defense")
        pylon = next(s for s in specs if s.id == wall.id + "-raid")
        self.assertEqual(pylon.p2_raid_target, "pylon")
        self.assertEqual(pylon.scoring_mode, "combat")
        self.assertEqual(wall.scoring_mode, "combat")
        self.assertEqual(raid.scoring_mode, "mineral-defense")
        self.assertTrue(raid.use_main_base)
        self.assertEqual(raid.pass_net_econ_min, 540)
        for field in ("p1_units", "p2_units", "p2_upgrades", "terrain", "max_loops"):
            self.assertEqual(getattr(wall, field), getattr(raid, field))
            self.assertEqual(getattr(wall, field), getattr(pylon, field))
        ladder = [s for s in specs if "ladder-defense" in s.patterns]
        self.assertEqual({s.id for s in ladder}, {
            "sc2-def-rd36-pvp-stalker-immortal-defense",
            "sc2-def-rd37-pvp-stalker-zealot-defense",
            "sc2-def-rd38-zvp-queen-stalker-defense",
            "sc2-def-rd39-tvt-marine-marauder-defense",
        })
        for scenario in ladder:
            self.assertTrue(scenario.origin_match_id)
            self.assertEqual(scenario.scoring_mode, "mineral-defense")
            self.assertFalse(scenario.p1_natural_units)
        near = next(s for s in specs if s.id == "sc2-def-rd32-tvt-banshee-mineral-cover")
        far = next(s for s in specs if s.id == "sc2-def-rd33-tvt-banshee-distant-cover")
        self.assertEqual(near.p2_units, far.p2_units)
        self.assertEqual(near.origin_match_id, far.origin_match_id)
        for scenario, mode, dx, dy in ((near, "mineral-line", -1, 5), (far, "distant", -4, -16)):
            self.assertEqual(scenario.turret_cover, mode)
            self.assertTrue(scenario.use_main_base)
            self.assertTrue(scenario.p2_pre_cloaked)
            self.assertEqual(scenario.scoring_mode, "mineral-defense")
            self.assertEqual(scenario.p1_units, [
                ("scv", 16, -3.2, 0), ("missile-turret", 1, dx, dy),
                ("command-center", 1, 3, -24),
            ])
            self.assertEqual(scenario.p2_units, [("banshee", 2, -4, 9.5)])
        for sid in ("sc2-def-rd30-zvt-queen-ling-reaper-defense",
                    "sc2-def-rd31-zvt-queen-speedling-reaper-defense"):
            defense = next(s for s in specs if s.id == sid)
            self.assertEqual(defense.scoring_mode, "mineral-defense")
            self.assertFalse(defense.fast_core)
        self.assertEqual(sum(1 for s in specs if s.fast_core), 115)

        raid = next(s for s in specs if s.id == "sc2-det-tvz-scan-burrowed-lurkers")
        self.assertEqual(raid.expected_abilities, [399])
        self.assertEqual(raid.p1_energy["orbital-command"], 55.0)
        self.assertTrue(raid.origin_match_id)

        oracle = next(s for s in specs if s.id == "sc2-def-rd29-pvp-oracle-probe-recovery")
        self.assertTrue(oracle.use_main_base)
        self.assertEqual(oracle.scoring_mode, "mineral-defense")
        self.assertEqual(oracle.pass_net_econ_min, 540)
        self.assertTrue(oracle.origin_match_id)

        # Verify Loop 79 Locust unit registration (free spawned ground + flying)
        self.assertEqual(self.arena.UNIT_IDS["locust"], 489)
        self.assertEqual(self.arena.UNIT_IDS["locust-mp"], 489)
        self.assertEqual(self.arena.UNIT_IDS["locust-flying"], 693)
        self.assertEqual(self.arena.UNIT_IDS["locust-mp-flying"], 693)
        self.assertEqual(self.arena.UNIT_VALUES[489], 0.0)
        self.assertEqual(self.arena.UNIT_VALUES[693], 0.0)
        self.assertIn(489, self.arena.COMBAT_IDS)
        self.assertIn(693, self.arena.AIR_UNIT_IDS)

        by_id = {s.id: s for s in specs}
        self.assertEqual(len(by_id), len(specs), "Duplicate scenario IDs found")

        loop79_pro_drills = {
            "sc2-sh-d01-pvz-colossi-archon-stand-clear-locusts": ("Protoss", "Zerg", "kiting-concave", "combat"),
            "sc2-sh-d02-pvz-stalker-immortal-retreat-locusts": ("Protoss", "Zerg", "kiting-concave", "combat"),
            "sc2-sh-d03-tvz-hellbat-tank-clear-locusts": ("Terran", "Zerg", "kiting-concave", "combat"),
            "sc2-lib-m01-tvz-dual-liberator-deadspace-harass": ("Terran", "Zerg", "runby-offense", "worker-runby"),
            "sc2-car-b01-zvp-hydras-viper-interceptor-burn": ("Zerg", "Protoss", "air-superiority", "combat"),
            "sc2-car-b02-tvp-bio-viking-binary-carrier-snipe": ("Terran", "Protoss", "air-superiority", "combat"),
        }
        for sid, (our_r, en_r, cat, smode) in loop79_pro_drills.items():
            self.assertIn(sid, by_id)
            sc = by_id[sid]
            self.assertTrue(sc.fast_core, f"{sid} must be fast_core=True")
            self.assertEqual(sc.our_race, our_r)
            self.assertEqual(sc.enemy_race, en_r)
            self.assertEqual(sc.category, cat)
            self.assertEqual(sc.scoring_mode, smode)
        self.assertTrue(by_id["sc2-lib-m01-tvz-dual-liberator-deadspace-harass"].use_p2_main_base)
        self.assertIn(2558, by_id["sc2-lib-m01-tvz-dual-liberator-deadspace-harass"].expected_abilities)
        self.assertIn(2542, by_id["sc2-car-b01-zvp-hydras-viper-interceptor-burn"].expected_abilities)

        # Loop 83: Swarm Host drills use mixed Zerg ground army (roach+hydra+swarm-host), 8t front vision, 11.5-12.5t SH gap
        for sh_sid in (
            "sc2-sh-d01-pvz-colossi-archon-stand-clear-locusts",
            "sc2-sh-d02-pvz-stalker-immortal-retreat-locusts",
            "sc2-sh-d03-tvz-hellbat-tank-clear-locusts",
        ):
            sc_sh = by_id[sh_sid]
            p2_names = [u[0] for u in sc_sh.p2_units]
            self.assertEqual(p2_names, ["roach", "hydralisk", "swarm-host"])
            self.assertIn("GlialReconstitution", sc_sh.p2_upgrades)
            self.assertIn("MuscularAugments", sc_sh.p2_upgrades)
            self.assertIn("GroovedSpines", sc_sh.p2_upgrades)
            p1_front = max(u[2] for u in sc_sh.p1_units)
            p2_front = min(u[2] for u in sc_sh.p2_units)
            sh_dx = next(u[2] for u in sc_sh.p2_units if u[0] == "swarm-host")
            self.assertLessEqual(p2_front - p1_front, 9.0)
            self.assertGreaterEqual(sh_dx - p1_front, 11.5)
            self.assertLessEqual(sh_dx - p1_front, 12.5)

        # Loop 83: Carrier drills include realistic Skytoss Storm + Archon support
        for car_sid in (
            "sc2-car-b01-zvp-hydras-viper-interceptor-burn",
            "sc2-car-b02-tvp-bio-viking-binary-carrier-snipe",
        ):
            sc_car = by_id[car_sid]
            p2_types = {u[0] for u in sc_car.p2_units}
            self.assertTrue({"carrier", "archon", "high-templar"} <= p2_types)
            self.assertIn("PsiStorm", sc_car.p2_upgrades)

        promoted_core = [
            "sc2-kit-k01-tvp-cyclone-lockon-kite-vs-stalker-immortal",
            "sc2-kit-k02-tvz-cyclone-hellion-kite-vs-speed-roaches",
            "sc2-kit-k03-zvp-hydra-roach-concave-vs-chargelot-archon",
            "sc2-kit-k04-tvp-bio-split-vs-disruptor-colossus",
            "sc2-kit-k05-pvz-glaive-adept-kite-vs-ling-bane",
            "sc2-real-t02-tank-marine-vs-roach-ling",
        ]
        for sid in promoted_core:
            self.assertIn(sid, by_id)
            self.assertTrue(by_id[sid].fast_core, f"{sid} must be promoted to fast_core=True")

        # Verify both new single-spawn flank drills exist, are fast_core, open terrain, single cohesive P1 clump
        f05 = by_id.get("sc2-flk-f05-zvt-single-spawn-ling-roach-wrap-vs-bio-tank")
        f06 = by_id.get("sc2-flk-f06-tvz-single-spawn-bio-split-arc-vs-tank-bane")
        self.assertIsNotNone(f05)
        self.assertIsNotNone(f06)
        assert f05 is not None and f06 is not None
        self.assertEqual(f05.our_race, "Zerg")
        self.assertEqual(f05.enemy_race, "Terran")
        self.assertEqual(f05.category, "flank-surround")
        self.assertEqual(f05.terrain, "open")
        self.assertTrue(f05.fast_core)
        self.assertTrue(all(dx < 0.0 and dy == 0.0 for _, _, dx, dy in f05.p1_units))
        self.assertTrue(all(dx > 0.0 for _, _, dx, _ in f05.p2_units))

        self.assertEqual(f06.our_race, "Terran")
        self.assertEqual(f06.enemy_race, "Zerg")
        self.assertEqual(f06.category, "flank-surround")
        self.assertEqual(f06.terrain, "open")
        self.assertTrue(f06.fast_core)
        self.assertTrue(all(dx < 0.0 and dy == 0.0 for _, _, dx, dy in f06.p1_units))
        self.assertTrue(all(dx > 0.0 for _, _, dx, _ in f06.p2_units))

    def test_loop83_bot_map_and_nomacro_cmd_and_batch_isolation(self) -> None:
        # BOT_MAP must reference real existing PascalCase bot files
        self.assertEqual(set(self.arena.BOT_MAP.keys()), {"Protoss", "Terran", "Zerg"})
        for race, (bname, container_path) in self.arena.BOT_MAP.items():
            self.assertTrue(container_path.startswith("/mothman-repo/bots/Mothman-"), f"{race}: {container_path}")
            rel = container_path.removeprefix("/mothman-repo/")
            self.assertTrue((REPO_ROOT / rel).is_file(), f"Missing bot entrypoint for {race}: {REPO_ROOT / rel}")
            self.assertTrue(bname.startswith("Mothman-"))

        # build_mothman_bot_cmd passes --no-macro by default and omits it only when allow_macro=True
        cmd_nomacro = self.arena.build_mothman_bot_cmd("Mothman-P", 8081, 8090, "MicroDummy")
        self.assertIn("--no-macro", cmd_nomacro)
        cmd_macro = self.arena.build_mothman_bot_cmd("Mothman-P", 8081, 8090, "MicroDummy", allow_macro=True)
        self.assertNotIn("--no-macro", cmd_macro)

        # partition_duel_batches strictly isolates allow_macro=True from --no-macro scenarios
        specs = self.arena.load_scenarios(str(SCENARIOS_JSON), REPO_ROOT)
        allow_macro_ids = {s.id for s in specs if s.allow_macro}
        expected_allow_macro = {
            "sc2-reg-r14-zvp-full-lifecycle-vs-15-kiting-probes",
            "sc2-reg-r15-tvp-full-lifecycle-vs-15-kiting-probes",
            "sc2-reg-r16-pvp-full-lifecycle-vs-15-kiting-probes",
            "sc2-ab-z10-queen-inject-and-creep-tumor-defense",
            "sc2-nc-11-terran-depot-wall-raise-and-lower-march",
            "sc2-nc-12-protoss-natural-wall-door-hold-and-open",
            "sc2-nc-16-queen-creep-tumor-highway-and-pillar-vision",
        }
        self.assertEqual(allow_macro_ids, expected_allow_macro)
        batches = self.arena.partition_duel_batches(specs)
        for _m, _r1, _r2, _bi, blist in batches:
            flags = {bool(s.allow_macro) for s in blist}
            self.assertEqual(len(flags), 1, f"Mixed allow_macro and --no-macro batch: {[s.id for s in blist]}")
            if True in flags:
                self.assertEqual(len(blist), 1, f"allow_macro scenario must be isolated: {[s.id for s in blist]}")

    def test_loop83_macro_leak_metrics_and_5014_spell_gating_and_summary(self) -> None:
        # Tactical abilities (Prism Warp-In 1413, Interceptor 1042, Nydus Worm 1768, Creep Tumor 3691,
        # Queen Inject 251, Mass Recall 3757, Energy Recharge 4126) MUST NOT trigger macro-leak counters!
        tactical_only = {"23": 120, "16": 40, "1413": 4, "1042": 8, "1768": 1, "3691": 2, "251": 1, "3757": 1, "4126": 1}
        m_clean = self.arena.compute_macro_leak_metrics(tactical_only)
        self.assertEqual(m_clean["macro_buildings_built"], 0)
        self.assertEqual(m_clean["macro_workers_trained"], 0)
        self.assertEqual(m_clean["macro_ability_cmds"], 0)
        self.assertEqual(m_clean["macro_ability_breakdown"], {})

        # Real L2 macro leaks: TrainProbe(1006) x2, BuildPylon(881) x1, ChronoBoost(3755) x1
        leaked = {"23": 50, "1006": 2, "881": 1, "3755": 1, "1413": 3}
        m_leak = self.arena.compute_macro_leak_metrics(leaked)
        self.assertEqual(m_leak["macro_buildings_built"], 1)
        self.assertEqual(m_leak["macro_workers_trained"], 2)
        self.assertEqual(m_leak["macro_ability_cmds"], 4)
        self.assertEqual(m_leak["macro_ability_breakdown"], {"1006": 2, "881": 1, "3755": 1})

        # evaluate_spell_verification handles 5.0.14-gated abilities on Base75689 cleanly
        sv_pg, is_pg = self.arena.evaluate_spell_verification([4111], 1, {}, requires_5014=True, engine_is_5014=False)
        self.assertIsNone(sv_pg)
        self.assertTrue(is_pg)

        sv_5014, is_pg_5014 = self.arena.evaluate_spell_verification([4111], 1, {}, requires_5014=True, engine_is_5014=True)
        self.assertFalse(sv_5014)
        self.assertFalse(is_pg_5014)

        sv_ok, is_pg_ok = self.arena.evaluate_spell_verification([4126], 1, {"4126": 1}, requires_5014=True, engine_is_5014=False)
        self.assertTrue(sv_ok)
        self.assertFalse(is_pg_ok)

        sv_miss, is_pg_miss = self.arena.evaluate_spell_verification([2338], 1, {}, requires_5014=False, engine_is_5014=False)
        self.assertFalse(sv_miss)
        self.assertFalse(is_pg_miss)

        # _build_aggregate_report excludes patch-gated rows from spell_checks_total and tracks --no-macro leaks only on allow_macro=False
        sample = [
            {
                "id": "sc2-ab-z01-infestor-microbial-shroud-vs-air-5014",
                "race": "Zerg", "tier": "canonical", "category": "ability-mastery",
                "winner": "Mothman", "win_type": "ko",
                "p1_lost_val": 200.0, "p2_lost_val": 600.0, "trade_ratio": 3.0,
                "expected_abilities": [4111], "spell_verified": None, "spell_patch_gated": True,
                "allow_macro": False, "macro_buildings_built": 0, "macro_workers_trained": 0, "macro_ability_cmds": 0,
            },
            {
                "id": "sc2-zvz-m02-roach-ravager-bile-concave",
                "race": "Zerg", "tier": "canonical", "category": "kiting-concave",
                "winner": "Mothman", "win_type": "ko",
                "p1_lost_val": 300.0, "p2_lost_val": 900.0, "trade_ratio": 3.0,
                "expected_abilities": [2338], "spell_verified": True,
                "allow_macro": False, "macro_buildings_built": 1, "macro_workers_trained": 0, "macro_ability_cmds": 1,
            },
            {
                "id": "sc2-reg-r16-pvp-full-lifecycle-vs-15-kiting-probes",
                "race": "Protoss", "tier": "regression", "category": "regression",
                "winner": "Mothman", "win_type": "econ_pass",
                "p1_lost_val": 100.0, "p2_lost_val": 750.0, "trade_ratio": 7.5,
                "allow_macro": True, "macro_buildings_built": 2, "macro_workers_trained": 3, "macro_ability_cmds": 5,
            },
        ]
        rep = self.arena._build_aggregate_report(
            argparse.Namespace(map="PersephoneAIE_v4.SC2Map"), sample, sc2_wall_ms=500.0, opp_mode="dummy"
        )
        s = rep["summary"]
        self.assertEqual(s["spell_checks_total"], 1)
        self.assertEqual(s["spell_verified_count"], 1)
        self.assertEqual(s["spell_verified_pct"], 100.0)
        self.assertEqual(s["spell_unverified_ids"], [])
        self.assertEqual(s["spell_patch_gated_count"], 1)
        self.assertEqual(s["spell_patch_gated_ids"], ["sc2-ab-z01-infestor-microbial-shroud-vs-air-5014"])
        self.assertEqual(s["total_macro_buildings_built"], 3)
        self.assertEqual(s["total_macro_workers_trained"], 3)
        self.assertEqual(s["total_macro_ability_cmds"], 6)
        self.assertEqual(s["nomacro_scenarios_total"], 2)
        self.assertEqual(s["nomacro_leak_count"], 1)
        self.assertEqual(s["nomacro_leak_scenarios"], ["sc2-zvz-m02-roach-ravager-bile-concave"])

    def test_loop83_strip_hidden_enemy_townhall_from_obs(self) -> None:
        def _mk_obs():
            units = [
                types.SimpleNamespace(tag=101, alliance=1, unit_type=59, pos=types.SimpleNamespace(x=25.0, y=25.0)),   # P1 own Nexus
                types.SimpleNamespace(tag=202, alliance=4, unit_type=86, pos=types.SimpleNamespace(x=150.0, y=150.0)), # P2 live Hatchery
                types.SimpleNamespace(tag=999, alliance=4, unit_type=86, pos=types.SimpleNamespace(x=150.0, y=150.0)), # P2 fog snapshot Hatchery
                types.SimpleNamespace(tag=303, alliance=4, unit_type=110, pos=types.SimpleNamespace(x=92.0, y=88.0)),  # P2 combat Roach
            ]
            return types.SimpleNamespace(raw_data=types.SimpleNamespace(units=units))

        # Non-main-base skirmish: strips BOTH live tag=202 and fog snapshot tag=999 at (150, 150)
        obs1 = _mk_obs()
        removed1 = self.arena.strip_hidden_enemy_townhall_from_obs(
            obs1, enemy_orig_th_tag=202, keep_enemy_th=False, enemy_orig_th_pos=(150.0, 150.0)
        )
        self.assertEqual(removed1, 2)
        self.assertEqual([u.tag for u in obs1.raw_data.units], [101, 303])

        # Main-base raid (keep_enemy_th=True): keeps everything intact
        obs2 = _mk_obs()
        removed2 = self.arena.strip_hidden_enemy_townhall_from_obs(
            obs2, enemy_orig_th_tag=202, keep_enemy_th=True, enemy_orig_th_pos=(150.0, 150.0)
        )
        self.assertEqual(removed2, 0)
        self.assertEqual(len(obs2.raw_data.units), 4)

    def test_loop83_pro_realism_catalog_upgrades_and_9_new_drills(self) -> None:
        specs = self.arena.load_scenarios(str(SCENARIOS_JSON), REPO_ROOT)
        by_id = {s.id: s for s in specs}

        # 1. All 9 new Tier 2 fast_core drills exist with proper matchups, upgrades, and categories
        new_9 = {
            "sc2-zvz-m01-ling-bane-micro-war": ("Zerg", "Zerg", "kiting-concave"),
            "sc2-zvz-m02-roach-ravager-bile-concave": ("Zerg", "Zerg", "kiting-concave"),
            "sc2-zvz-m03-muta-ling-bane-vs-hydra-lurker": ("Zerg", "Zerg", "air-superiority"),
            "sc2-tvt-m01-marine-tank-viking-leapfrog": ("Terran", "Terran", "high-ground-ramp"),
            "sc2-tvt-m02-reaper-hellion-early-skirmish": ("Terran", "Terran", "kiting-concave"),
            "sc2-pvp-m01-blink-immortal-disruptor-skirmish": ("Protoss", "Protoss", "spellcasters"),
            "sc2-pvp-m02-shield-battery-overcharge-hold": ("Protoss", "Protoss", "early-rush-defense"),
            "sc2-pvz-m01-2adept-shade-harass-vs-queen-ling": ("Protoss", "Zerg", "runby-offense"),
            "sc2-pvz-m02-speedling-flood-incomplete-wall-hold": ("Protoss", "Zerg", "early-rush-defense"),
        }
        for sid, (r1, r2, cat) in new_9.items():
            self.assertIn(sid, by_id)
            sc = by_id[sid]
            self.assertTrue(sc.fast_core, f"{sid} must be fast_core=True")
            self.assertEqual((sc.our_race, sc.enemy_race, sc.category), (r1, r2, cat))
        self.assertIn(2338, by_id["sc2-zvz-m02-roach-ravager-bile-concave"].expected_abilities)
        self.assertIn(2346, by_id["sc2-pvp-m01-blink-immortal-disruptor-skirmish"].expected_abilities)
        self.assertIn(2544, by_id["sc2-pvz-m01-2adept-shade-harass-vs-queen-ling"].expected_abilities)
        self.assertTrue(by_id["sc2-pvz-m01-2adept-shade-harass-vs-queen-ling"].use_p2_main_base)
        self.assertTrue(by_id["sc2-pvp-m02-shield-battery-overcharge-hold"].use_main_base)
        self.assertTrue(by_id["sc2-pvz-m02-speedling-flood-incomplete-wall-hold"].use_main_base)

        # 2. All 5 previously zero-creep Zerg scenarios now have creep (tumor or main Hatchery)
        self.assertTrue(any(u[0] == "creep-tumor-burrowed" for u in by_id["sc2-spl-sp09-zvp-queen-transfuse-brood-hydra-vs-voidray"].p1_units))
        self.assertTrue(any(u[0] == "creep-tumor-burrowed" for u in by_id["sc2-real-z04-queen-ultra-ling-vs-stalker-immortal"].p1_units))
        self.assertTrue(any(u[0] == "creep-tumor-burrowed" for u in by_id["sc2-det-d03-p-nonblink-dt-stalker-vs-spores-roach-hydra"].p2_units))
        self.assertTrue(any(u[0] == "creep-tumor-burrowed" for u in by_id["sc2-trn-n15-pvz-prism-cliff-ladder-immortals"].p2_units))
        self.assertTrue(by_id["sc2-rsh-er04-zvp-proxy-voidray-queen-spore-hold"].use_main_base)

        # 3. Zero mineral-line-harass scenarios lack a main-base TownHall
        no_th_mlh = [s.id for s in specs if s.terrain == "mineral-line-harass" and not s.use_main_base and not s.use_p2_main_base]
        self.assertEqual(no_th_mlh, [], f"mineral-line-harass drills missing TownHall: {no_th_mlh}")

        # 4. Intentional premise preservation: blk-b01 keeps P2 non-Blink, rmp-h06 keeps no flying Medivac
        self.assertEqual(by_id["sc2-blk-b01-pvp-12-blink-stalkers-vs-14-stalkers"].p2_upgrades, [])
        self.assertFalse(any(u[0] == "medivac" for u in by_id["sc2-rmp-h06-tvp-blind-uphill-scan-tank-break"].p1_units))


if __name__ == "__main__":
    unittest.main()
