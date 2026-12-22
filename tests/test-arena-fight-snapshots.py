"""Observed combat pairs, independent of the SC2 client and protocol packages."""
import importlib.util
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace as NS

spec = importlib.util.spec_from_file_location(
    "arena_snapshots", Path(__file__).resolve().parents[1] / "tools/sc2-tactics-arena.py"
)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def unit(tag, kind=33, hp=100.0):
    return NS(tag=tag, unit_type=kind, health=hp, health_max=175.0, shield=12.0,
              shield_max=20.0, energy=31.5, is_flying=kind == 499,
              pos=NS(x=11.25, y=4.125))


class OpeningSiteTest(unittest.TestCase):
    def test_trial_reserves_retreat_lane_without_moving_regular_drills(self):
        terrain = arena.MapTerrainAnalyzer.__new__(arena.MapTerrainAnalyzer)
        terrain.w, terrain.h, terrain.start_locs = 160, 176, []
        # The initial eight-tile half-width is open, but the trial's
        # reflected move from (76, 88) to (67, 88) would cross a cliff.
        terrain.is_pathable = lambda x, y, margin: x != 71
        standard = terrain._find_open_site(8, 5)
        self.assertEqual((standard.cx, standard.cy), (80, 88))
        trial = terrain._find_open_site(8, 5, retreat_room=10, fallback=standard)
        self.assertEqual(trial.terrain, "open")
        self.assertGreater(trial.cx - 18, 71)
        self.assertEqual(terrain._find_open_site(8, 5), standard)
        terrain.is_pathable = lambda x, y, margin: False
        self.assertIs(terrain._find_open_site(8, 5, retreat_room=10, fallback=standard), standard)

    def test_blocked_back_line_moves_both_sides_without_changing_next_drill(self):
        terrain = arena.MapTerrainAnalyzer.__new__(arena.MapTerrainAnalyzer)
        terrain.w, terrain.h, terrain.start_locs = 160, 176, []
        original = arena.ArenaSite("open", 80, 88)
        terrain.sites = {"open": original}
        terrain.is_pathable = lambda x, y, margin=8: (x, y) != (91, 91)

        def scenario(name):
            return arena.SkirmishSpec("line", "Zerg", "Terran", "",
                                      [("baneling", 11, 4, 2)], [(name, 7, 11, 3)])

        line = scenario("marine")
        moved = terrain.scenario_site(line)
        self.assertNotEqual(moved, original)
        self.assertEqual(terrain.resolve_spawn_point(line, "baneling", 4, 2),
                         (moved.cx + 4, moved.cy + 2))
        self.assertEqual(terrain.resolve_spawn_point(line, "marine", 11, 3),
                         (moved.cx + 11, moved.cy + 3))
        self.assertIs(terrain.scenario_site(scenario("medivac")), original)
        self.assertIs(terrain.scenario_site(scenario("bunker")), original)

    def test_displacement_uses_side_and_nearest_matching_type(self):
        spec = arena.SkirmishSpec("line", "Zerg", "Zerg", "",
                                  [("roach", 1, -14, 0), ("roach", 1, 14, 0)],
                                  [("roach", 1, -14, 0)])
        near = unit(1, arena.UNIT_IDS["roach"])
        far = unit(2, arena.UNIT_IDS["roach"])
        near.pos, far.pos = NS(x=66, y=88), NS(x=94, y=88)
        check = arena.formation_check(spec, arena.ArenaSite("open", 80, 88), [far, near], [far])
        self.assertEqual([(r["side"], r["distance"]) for r in check["displaced"]], [(2, 28)])


class FightSnapshotsTest(unittest.TestCase):
    def test_first_observation_at_or_after_eight_seconds(self):
        pair = arena.FightSnapshots(10, 8, (1, 1))
        tank = unit(12)
        vipers = [unit(99, 499)]
        pair.observe(10, [tank], vipers, 10)
        tank.health = 50.0
        pair.observe(186, [tank], vipers, 186)
        pair.observe(194, [tank], [], 186)
        pair.observe(202, [], [], 202)
        result = json.loads(json.dumps(pair.report()))
        self.assertEqual(result["flags"], [])
        self.assertEqual(result["horizon_loops"], 180)
        self.assertEqual(result["version"], 1)
        self.assertEqual(result["start"]["p1"][0], {
            "type": "siege-tank", "tag": 12, "hp": 100.0, "hp_max": 175.0,
            "shield": 12.0, "shield_max": 20.0, "energy": 31.5, "flying": False,
            "x": 11.25, "y": 4.125,
        })
        self.assertTrue(result["start"]["p2"][0]["flying"])
        self.assertEqual(result["end"]["loop"], 194)
        self.assertEqual(result["end"]["p2_loop"], 186)
        self.assertEqual(result["end"]["p2_source"], "owner")
        self.assertEqual(result["end"]["p1"][0]["hp"], 50.0)
        self.assertEqual(result["end"]["p2"], [])

    def test_debug_values_observed_and_early_end(self):
        pair = arena.FightSnapshots(0, 4, (1, 1), health_override=True, energy_override=True)
        pair.observe(0, [unit(11)], [unit(12)], 0)
        pair.observe(4, [unit(11, hp=17.0)], [unit(12)], 0)
        pair.observe(8, [], [unit(12)], 8)
        result = pair.report()
        self.assertEqual(result["flags"], ["energy_override", "health_override", "p2_stale"])
        self.assertEqual(result["start"]["loop"], 4)
        self.assertEqual(result["start"]["p1"][0]["hp"], 17.0)
        self.assertEqual(result["start"]["p2_source"], "stale")
        self.assertEqual(result["end"]["loop"], 8)
        self.assertEqual(result["end"]["p1"], [])

    def test_fog_cargo_and_partial_roster(self):
        pair = arena.FightSnapshots(100, 4, (2, 2))
        transport = unit(17, 54)
        transport.passengers = [unit(34)]
        pair.observe(100, [transport], [unit(21, 1000000)], None)
        pair.observe(108, [transport], [], 100)
        result = pair.report()
        self.assertEqual(result["flags"], ["cargo", "incomplete_start", "p2_missing",
                                           "p2_stale", "unknown_type"])
        self.assertIsNone(result["start"]["p2_loop"])
        self.assertEqual(result["start"]["p2_source"], "visible")
        self.assertEqual(result["end"]["p2_source"], "stale")

    def test_retry_owner_state_after_debug_without_skipping_casualty(self):
        pair = arena.FightSnapshots(0, 4, (1, 1), energy_override=True)
        pair.observe(4, [unit(1)], [unit(2)], 0)
        pair.observe(8, [unit(1)], [unit(2)], 4)
        pair.observe(188, [unit(1)], [], 188)
        result = pair.report()
        self.assertEqual(result["start"]["loop"], 8)
        self.assertEqual(result["flags"], ["energy_override"])
        self.assertEqual(result["end"]["loop"], 188)

    def test_no_fabricated_second_sample(self):
        pair = arena.FightSnapshots(1, 4, (1, 1), health_override=True)
        pair.observe(1, [unit(11)], [unit(12)], 1)
        result = pair.report()
        self.assertEqual(result["flags"], ["health_override", "missing_end", "pre_override"])
        self.assertIsNone(result["end"])


if __name__ == "__main__":
    unittest.main()
