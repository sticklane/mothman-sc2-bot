from types import SimpleNamespace as NS
import unittest

from test_live_dual import arena


def unit(tag, name, x, y):
    return NS(tag=tag, unit_type=arena.UNIT_IDS[name], pos=NS(x=x, y=y),
              health=100, shield=0, weapon_cooldown=0)


def fixture():
    return {"id": "static-support", "fights": [
        {"source": {"drill_id": "queen-drill"},
         "p1_units": [["queen", 1, -5, 0], ["creep-tumor-burrowed", 1, -4, 0]],
         "p2_units": [["stalker", 1, 5, 0]]},
        {"source": {"drill_id": "ward-drill"},
         "p1_units": [["roach", 1, -5, 0], ["creep-tumor-burrowed", 1, -4.5, 0]],
         "p2_units": [["stalker", 1, 5, 0], ["oracle-stasis-trap", 1, 0, -2],
                      ["oracle-stasis-trap", 1, 0, 2]]},
    ]}


class StaticFronts(unittest.TestCase):
    def test_source_backed_fronts_allow_static_support(self):
        first, second = arena.parse_fights(fixture())
        self.assertIn(("creep-tumor-burrowed", 1, -4, 0), first[1])
        self.assertIn(("oracle-stasis-trap", 1, 0, -2), second[2])
        self.assertIn(("oracle-stasis-trap", 1, 0, 2), second[2])

    def test_static_only_side_is_invalid_in_source_backed_fight(self):
        required = fixture()
        required["fights"][0]["p1_units"].pop(0)
        with self.assertRaisesRegex(ValueError, "each fight needs nearby combat units"):
            arena.parse_fights(required)

    def test_creep_slots_stay_at_each_assigned_front(self):
        scenario = NS(fights=arena.parse_fights(fixture()))
        sites = [arena.ArenaSite("open", 50, 50), arena.ArenaSite("open", 100, 50)]
        terrain = NS(resolve_spawn_point=lambda scenario, unit, x, y, site_override:
                     (site_override.cx + x, site_override.cy + y))
        self.assertEqual(list(arena.front_creep_tumors(scenario, terrain, sites)),
                         [(1, 1, (46, 50)), (1, 1, (95.5, 50))])

    def test_static_support_is_verified_and_kept_out_of_combat_tags_and_trade(self):
        block = {"drill_id": "archive"}
        ours = [("marine", 1, -4, 0)]
        enemy = [("stalker", 1, 5, 0), ("oracle-stasis-trap", 1, 0, -2)]
        spec = arena.SkirmishSpec("test", "Terran", "Protoss", "", ours, enemy)
        spec.fights = [(block, ours, enemy)]
        runner = arena.ConcurrentFights(spec, [arena.ArenaSite("open", 50, 60)])
        marine = unit(1, "marine", 46, 60)
        stalker = unit(2, "stalker", 55, 60)
        ward = unit(3, "oracle-stasis-trap", 50, 58)
        runner.start([marine], [stalker, ward], 120)
        self.assertEqual(runner.report()["errors"], [])
        row, = runner.rows
        self.assertEqual(row["starting_tags"], [[1], [2]])
        self.assertEqual(row["static_support"][1], [(ward.unit_type, 50, 58, 3)])
        self.assertEqual(row["enemy_start"], arena.UNIT_VALUES[stalker.unit_type])
        self.assertEqual(arena.drill_trade_value(spec, [stalker, ward]), row["enemy_start"])
        bad = arena.ConcurrentFights(spec, [arena.ArenaSite("open", 50, 60)])
        ward.pos.y += 4
        bad.start([marine], [stalker, ward], 120)
        self.assertEqual(bad.report()["errors"], ["fight 1 enemy static support displaced"])


if __name__ == "__main__":
    unittest.main()
