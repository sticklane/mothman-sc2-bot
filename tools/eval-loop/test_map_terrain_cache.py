"""Unit tests for offline map terrain cache & causal creep tracker (`map_terrain_cache.py`)."""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import map_terrain_cache as MTC


def _synthetic_grid() -> MTC.MapTerrainGrid:
    """Create a 64x64 synthetic map with high ground (y<30), ramp (y=30..34, x=28..35), low ground (y>34)."""
    h, w = 64, 64
    elev = np.full((h, w), 143, dtype=np.uint8)  # cliff level 1 (low ground)
    elev[:30, :] = 159  # cliff level 2 (high ground, +16 u8 counts)
    pathable = np.ones((h, w), dtype=np.uint8)
    # Border walls
    pathable[:4, :] = 0
    pathable[-4:, :] = 0
    pathable[:, :4] = 0
    pathable[:, -4:] = 0
    # Cliff seam at y=29..36 everywhere EXCEPT narrow 3-tile main ramp x=30..33
    pathable[29:36, :] = 0
    pathable[29:36, 30:33] = 1
    for step, y in enumerate(range(29, 36)):
        elev[y, 30:33] = 159 - (step + 1) * 2  # smooth slope 157..145

    ramp_u8 = MTC.compute_ramp_from_elev_pathable(elev, pathable)
    open_u8 = MTC.compute_openness_u8(pathable)
    return MTC.MapTerrainGrid(elev, pathable, ramp_u8, open_u8, (4, 4, 60, 60), "synthetic")


class TestMapTerrainCache(unittest.TestCase):
    def test_elevation_ramp_openness_and_roundtrip(self) -> None:
        g = _synthetic_grid()
        # 1 cliff level = +16 u8 counts -> +0.50 in Rust pro_policy.rs `(a - b) / 32.0`.
        self.assertAlmostEqual(g.high_ground_adv(20.0, 20.0, 20.0, 45.0), 0.5, places=5)
        self.assertAlmostEqual(g.high_ground_adv(20.0, 45.0, 20.0, 20.0), -0.5, places=5)
        self.assertAlmostEqual(g.high_ground_adv(20.0, 20.0, 40.0, 20.0), 0.0, places=5)

        # Ramp cells detected on slope, NOT on flat open plateau.
        self.assertTrue(g.is_ramp(31.5, 32.5))
        self.assertFalse(g.is_ramp(18.5, 18.5))
        self.assertFalse(g.is_ramp(18.5, 48.5))
        self.assertTrue(g.has_ramp_within(31.5, 27.0, radius=8.0))
        self.assertFalse(g.has_ramp_within(12.0, 12.0, radius=6.0))

        # Openness: open plains = 1.0, narrow 3-tile ramp choke < 0.65, openness matches exact stencil.
        self.assertAlmostEqual(g.openness(18.5, 18.5), 1.0, places=2)
        self.assertLess(g.openness(31.5, 32.5), 0.65)
        self.assertAlmostEqual(g.openness(31.5, 32.5), g.openness_exact(31.5, 32.5), delta=0.005)

        # NPZ save/load round-trip preserves all arrays bit-identically.
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "syn.npz"
            g.save_npz(p)
            g2 = MTC.MapTerrainGrid.load_npz(p, "syn")
            self.assertEqual(g2.playable, g.playable)
            np.testing.assert_array_equal(g2.elevation_u8, g.elevation_u8)
            np.testing.assert_array_equal(g2.pathable_u8, g.pathable_u8)
            np.testing.assert_array_equal(g2.ramp_u8, g.ramp_u8)
            np.testing.assert_array_equal(g2.choke_openness_u8, g.choke_openness_u8)

    def test_real_local_sc2map_decode_when_available(self) -> None:
        arena = Path(os.environ.get("SC2_LOCAL_ARENA", str(Path.home() / "sc2-local-arena")))
        incorporeal = arena / "maps" / "IncorporealAIE_v4.SC2Map"
        if not incorporeal.is_file():
            self.skipTest("Local IncorporealAIE_v4.SC2Map not present")
        g = MTC.parse_map_archive(incorporeal)
        self.assertEqual((g.width, g.height), (152, 176))
        self.assertEqual(g.playable, (15, 11, 141, 153))
        # P2 main (123, 24) is 2 cliff levels (+32 u8) above P2 natural (123, 52) on IncorporealAIE_v4.
        e_main = g.elevation(123.5, 24.5)
        e_nat = g.elevation(123.5, 52.5)
        self.assertIsNotNone(e_main)
        self.assertIsNotNone(e_nat)
        self.assertEqual(e_main - e_nat, 32)
        self.assertAlmostEqual(g.high_ground_adv(123.5, 24.5, 123.5, 52.5), 1.0, places=5)
        # Main ramp around (108, 28) is detected as ramp & tighter openness than open natural (123, 52).
        self.assertTrue(g.has_ramp_within(108.5, 28.5, radius=4.0))
        self.assertGreater(g.openness(123.5, 52.5), g.openness(108.5, 28.5))

    def test_creep_field_growth_recession_cliff_and_zvz_ownership(self) -> None:
        g = _synthetic_grid()
        tracker = MTC.CreepFieldTracker(terrain=g)

        # Player 1 starting Hatchery at low ground (32, 46): mature immediately at t=0.
        tracker.on_unit_born(101, 1, "Hatchery", 32.0, 46.0, tick=0)
        self.assertTrue(tracker.on_any_creep(32.0, 46.0, tick=0))
        self.assertTrue(tracker.on_player_creep(1, 32.0, 54.0, tick=0))   # dist 8 <= 10
        self.assertFalse(tracker.on_player_creep(1, 32.0, 57.0, tick=0))  # dist 11 > 10
        self.assertFalse(tracker.on_player_creep(2, 32.0, 46.0, tick=0))  # ZvZ ownership isolation

        # Cliff non-climbing: tumor placed at low ground (18, 36, elev=143) CANNOT climb sheer cliff
        # onto high ground (18, 28, elev=159, +16 > 8), even though distance is only 8.0t <= 10.0t!
        tracker.on_unit_born(102, 1, "CreepTumorBurrowed", 18.0, 36.0, tick=1000)
        # Before full growth (t=1000): r = 2.0t -> (18, 41) dist 5 NOT yet covered!
        self.assertFalse(tracker.on_player_creep(1, 18.0, 41.0, tick=1000))
        # After full growth (t=1000 + 800 = 1800): r = 10.0t -> low ground (18, 44) covered,
        # high ground (18, 28) blocked by cliff!
        self.assertTrue(tracker.on_player_creep(1, 18.0, 44.0, tick=1800))
        self.assertFalse(tracker.on_player_creep(1, 18.0, 28.0, tick=1800))

        # Fog-of-war enemy creep gating: unseen until marked seen by opponent.
        self.assertFalse(
            tracker.on_player_creep(1, 18.0, 44.0, tick=1800, require_seen_by_opponent=True)
        )
        tracker.mark_seen_by_opponent(102, tick=1900)
        self.assertFalse(
            tracker.on_player_creep(1, 18.0, 44.0, tick=1850, require_seen_by_opponent=True)
        )
        self.assertTrue(
            tracker.on_player_creep(1, 18.0, 44.0, tick=1900, require_seen_by_opponent=True)
        )

        # Death persistence + linear recession: tumor 102 dies at tick 2000.
        tracker.on_unit_died(102, tick=2000)
        # Still full radius during 224-loop hold window (t=2200).
        self.assertTrue(tracker.on_player_creep(1, 18.0, 44.0, tick=2200))
        # Halfway through 560-loop recession (t=2000 + 224 + 280 = 2504): r = 5.0t -> dist 8 gone, dist 3 still there.
        self.assertFalse(tracker.on_player_creep(1, 18.0, 44.0, tick=2504))
        self.assertTrue(tracker.on_player_creep(1, 18.0, 39.0, tick=2504))
        # Fully expired at t=2000 + 784 = 2784.
        self.assertFalse(tracker.on_player_creep(1, 18.0, 36.0, tick=2784))

        # Player 2 Hatchery on high ground (32, 16) + forward reach projection toward (32, 46).
        tracker.on_unit_born(201, 2, "Hatchery", 32.0, 16.0, tick=0)
        r0 = tracker.creep_forward_reach(2, (32.0, 16.0), (32.0, 46.0), tick=500)
        self.assertAlmostEqual(r0, 10.0 / 30.0, places=3)
        tracker.on_unit_born(202, 2, "CreepTumorBurrowed", 32.0, 26.0, tick=600)
        r1 = tracker.creep_forward_reach(2, (32.0, 16.0), (32.0, 46.0), tick=1500)
        self.assertAlmostEqual(r1, 20.0 / 30.0, places=3)
        # Coverage fraction near Player 2 base is > 0.3, near empty corner is 0.0.
        self.assertGreater(tracker.creep_coverage_frac(2, 32.0, 16.0, tick=500), 0.3)
        self.assertEqual(tracker.creep_coverage_frac(2, 54.0, 54.0, tick=500), 0.0)

    def test_cancelled_creep_source_never_emits_creep_and_cache_lookup(self) -> None:
        g = _synthetic_grid()
        tracker = MTC.CreepFieldTracker(terrain=g)
        # Hatchery started at t=1000, cancelled/killed at t=1500 before active_tick (2590).
        tracker.on_unit_init(301, 1, "Hatchery", 50.0, 50.0, tick=1000)
        tracker.on_unit_died(301, tick=1500)
        for t in (1000, 1400, 1500, 1700, 2600, 3000):
            self.assertFalse(tracker.on_player_creep(1, 50.0, 50.0, tick=t))

        # Cache index round-trip by digest and normalized title.
        with tempfile.TemporaryDirectory() as td:
            cdir = Path(td)
            (cdir / "grids").mkdir()
            g.save_npz(cdir / "grids" / "deadbeef.npz")
            MTC._atomic_write_json(
                cdir / "index.json",
                {
                    "by_digest": {"deadbeef": {"file": "grids/deadbeef.npz"}},
                    "by_title": {"[ESL] Oceanborn LE": "deadbeef"},
                    "by_norm_title": {MTC.normalize_map_title("[ESL] Oceanborn LE"): "deadbeef"},
                },
            )
            cache = MTC.MapTerrainCache(cdir)
            self.assertIsNotNone(cache.get_by_digest("DEADBEEF"))
            self.assertIsNotNone(cache.get_by_title("[ESL] Oceanborn LE"))
            self.assertIsNotNone(cache.get_by_title("Oceanborn AIE v2"))
            self.assertIsNone(cache.get_by_title("Nonexistent Map"))


if __name__ == "__main__":
    unittest.main()
