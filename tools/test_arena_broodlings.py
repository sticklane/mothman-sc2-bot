"""Keep debug-generated Broodlings and stale clearance signals out of new fights."""

import runpy
import unittest
from pathlib import Path
from types import SimpleNamespace


arena = runpy.run_path(str(Path(__file__).with_name("sc2-tactics-arena.py")))
defer = arena["defer_broodling_cleanup"]
rival_clear = arena["rival_setup_clear"]
ready = arena["duel_setup_ready"]


class TestArenaBroodlings(unittest.TestCase):
    def setUp(self):
        self.state = {"phase_start_loop": 114, "p2_clear_ok": True}

    def observe_rival(self, loop, *types):
        units = [SimpleNamespace(unit_type=uid) for uid in types]
        self.state["p2_clear_ok"] = rival_clear(self.state, loop, units)

    def test_reaper_defense_setup_requires_both_clean_observations(self):
        # Spawning Pool removed at 114, Broodlings born at 123 in the replay.
        defer(self.state, 114, [arena["UPGRADE_SPECS"]["MetabolicBoost"][1]])
        self.observe_rival(118)
        self.assertFalse(ready(None, self.state, 118, []))
        self.assertFalse(ready(None, self.state, 123, [object()]))
        self.assertFalse(ready(None, self.state, 130, []))
        self.observe_rival(130)
        self.assertTrue(ready(None, self.state, 130, []))

    def test_late_rival_cleanup_restarts_wait(self):
        defer(self.state, 114, [101])
        self.observe_rival(122, 97)
        self.observe_rival(130)
        self.assertFalse(ready(None, self.state, 130, []))
        self.observe_rival(138, 289)
        self.assertFalse(ready(None, self.state, 138, []))
        self.observe_rival(142)
        self.assertTrue(ready(None, self.state, 142, []))

    def test_late_own_cleanup_drops_stale_rival_acknowledgment(self):
        self.observe_rival(118)
        defer(self.state, 118, [arena["UNIT_IDS"]["evolution-chamber"]])
        self.assertFalse(ready(None, self.state, 134, []))
        self.observe_rival(134)
        self.assertTrue(ready(None, self.state, 134, []))

    def test_research_and_prerequisites(self):
        for race, building, _, _, _, tech in arena["UPGRADE_SPECS"].values():
            for uid in (building, tech):
                if uid is None:
                    continue
                with self.subTest(race=race, uid=uid):
                    state = dict(self.state)
                    defer(state, 114, [uid])
                    self.assertEqual("upgrade_cleanup_until" in state, race == "Zerg")

    def test_normal_cleanup_does_not_delay_next_drill(self):
        defer(self.state, 114, [arena["UNIT_IDS"]["drone"]])
        self.observe_rival(118)
        self.assertTrue(ready(None, self.state, 118, []))


if __name__ == "__main__":
    unittest.main()
