"""Exercise owner attribution at the two-player combat release."""

import importlib.util
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

path = Path(__file__).with_name("sc2-tactics-arena.py")
spec = importlib.util.spec_from_file_location("arena_duel_roster", path)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def unit(tag, owner, alliance, name, x, *, display=1):
    return SimpleNamespace(
        tag=tag,
        owner=owner,
        alliance=alliance,
        unit_type=arena.UNIT_IDS[name],
        pos=SimpleNamespace(x=x, y=0),
        display_type=display,
        facing=0.0,
        weapon_cooldown=0.0,
        orders=[],
    )


class DuelLobbyNames(unittest.TestCase):
    def test_mirror_packages_receive_distinct_names_in_the_lobby(self):
        for race in ("P", "T", "Z"):
            name = f"Mothman-{race}"
            self.assertEqual(
                arena.duel_lobby_names(name, name), (f"{name}-P1", f"{name}-P2")
            )

    def test_distinct_packages_and_dummy_keep_their_lobby_names(self):
        for opponent in ("Mothman-T", "Mothman-P-P2", "MicroDummy"):
            self.assertEqual(
                arena.duel_lobby_names("Mothman-P", opponent), ("Mothman-P", opponent)
            )


class DuelRosterOwnership(unittest.TestCase):
    def setUp(self):
        self.state = {"arena_cx": 0, "arena_cy": 0, "orig_th_tags": {7, 8}}
        self.p1 = [unit(1, 1, 1, "stalker", 2), unit(2, 1, 1, "stalker", 23)]
        self.p2 = [unit(3, 2, 4, "adept", 7), unit(4, 2, 4, "sentry", 27)]
        self.halls = [unit(7, 1, 1, "nexus", 0), unit(8, 1, 1, "nexus", 25)]

    def test_owner_view_does_not_count_the_defenders_as_attackers(self):
        dual = arena.TwoBaseDefense((0, 0), (25, 0), {})
        scen = arena.SkirmishSpec(
            "paired-test",
            "Protoss",
            "Protoss",
            "",
            [("stalker", 1, 2, 0)],
            [("adept", 1, 7, 0)],
            p1_natural_units=[("stalker", 1, -2, 0)],
            p2_natural_units=[("sentry", 1, 2, 0)],
        )
        raw = self.p1 + self.p2 + self.halls
        last_observation = arena.attacking_units(
            raw, self.state, False, False, owner_view=True
        )
        dual.start(scen, self.p1, last_observation, raw, True)
        self.assertTrue(dual.valid)
        self.assertEqual(dual.assignment, {3: "main", 4: "natural"})
        dual.start(scen, self.p1, last_observation[:1], raw, True)
        self.assertFalse(dual.valid)
        self.assertEqual(dual.errors, ["natural attackers differ from plan"])

    def test_fallback_requires_visible_enemy_and_owner(self):
        disguised = unit(5, 1, 4, "adept", 5)
        same_owner_snapshot = unit(6, 2, 4, "adept", 7, display=2)
        allied_listing = unit(9, 2, 1, "adept", 7)
        rows = self.p1 + self.p2 + [disguised, same_owner_snapshot, allied_listing]
        fallback = arena.attacking_units(
            rows, self.state, False, False, owner_view=False
        )
        self.assertEqual([u.tag for u in fallback], [3, 4])
        owner = arena.attacking_units(rows, self.state, False, False, owner_view=True)
        self.assertEqual([u.tag for u in owner], [3, 4, 9])

    def test_worker_rush_still_includes_distant_raiders(self):
        rows = self.p2 + [unit(5, 2, 4, "probe", 45), unit(6, 2, 4, "probe", 5)]
        regular = arena.attacking_units(rows, self.state, True, False, owner_view=True)
        self.assertEqual([u.tag for u in regular], [3, 4, 6])
        rush = arena.attacking_units(rows, self.state, True, True, owner_view=True)
        self.assertEqual([u.tag for u in rush], [3, 4, 5, 6])


if __name__ == "__main__":
    unittest.main()
