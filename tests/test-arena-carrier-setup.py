"""Release both players on the same undamaged Carrier drill observation."""
import importlib.util
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace as NS

spec = importlib.util.spec_from_file_location(
    "carrier_arena", Path(__file__).resolve().parents[1] / "tools/sc2-tactics-arena.py"
)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def create(owner, kind="carrier", quantity=1):
    unit = NS(owner=owner, unit_type=arena.UNIT_IDS[kind], quantity=quantity)
    return NS(create_unit=unit, HasField=lambda name: name == "create_unit")


def ship(tag, busy=False):
    return NS(tag=tag, alliance=1, unit_type=arena.UNIT_IDS["carrier"],
              orders=[NS(ability_id=1042)] if busy else [], weapon_cooldown=0,
              health=300, health_max=300, shield=150, shield_max=150)


class CarrierSetupTest(unittest.TestCase):
    def setUp(self):
        self.scen = arena.SkirmishSpec("fleet", "Protoss", "Zerg", "", [], [])
        self.admin = NS(HasField=lambda name: False)

    def test_only_the_carriers_and_admin_commands_run_early(self):
        for owner in (1, 2):
            ships = create(owner, quantity=2)
            escort = create(owner, "tempest")
            enemy = create(3 - owner, "hydralisk")
            commands = [escort, ships, enemy, self.admin]
            setup = arena.stage_carriers(self.scen, commands, 104, 4)
            self.assertEqual(commands, [ships, self.admin])
            self.assertEqual(setup.deferred, [escort, enemy])
            self.assertEqual((setup.owner, setup.count), (owner, 2))
            self.assertFalse(setup.playable.is_set())
            setup.playable.set()

    def test_replay_entrance_stages_both_sides_before_the_first_hit(self):
        self.scen.replay_origin = [68.5, 40.5]
        self.assertFalse(arena.quiet_stalemate(self.scen, 400, 300, False))
        actors = [create(1, "zealot", 6), create(2, "marine")]
        for loop in (16, 48, 52, 56, 60, 64, 68, 120):
            commands = [*actors, self.admin]
            setup = arena.stage_combat(commands, loop, replay=True)
            self.assertEqual(commands, [self.admin])
            self.assertEqual(setup.deferred, actors)
            self.assertEqual(setup.dispatch, 124)
            condition = {side: arena.opening_condition([ship(1)]) for side in ("p1", "p2")}
            setup.verify(128, 128, True, condition)
            condition["p1"]["hp_missing"] = 6
            with self.assertRaises(ValueError):
                setup.verify(128, 128, True, condition)

    def test_opening_comparison_ignores_new_tags_but_not_cargo_or_position(self):
        def bunker(tag):
            return NS(tag=tag, unit_type=24, health=400, shield=0, energy=0,
                      weapon_cooldown=0, pos=NS(x=68.5, y=7.5),
                      passengers=[NS(unit_type=48) for _ in range(4)])

        baseline = arena.opening_roster([bunker(10)])
        other = bunker(100)
        self.assertEqual(baseline, arena.opening_roster([other]))
        other.pos.y += 1
        self.assertNotEqual(baseline, arena.opening_roster([other]))
        other.pos.y -= 1
        other.passengers.pop()
        self.assertNotEqual(baseline, arena.opening_roster([other]))

    def test_every_carrier_must_queue_and_finish_on_its_owners_connection(self):
        setup = arena.CombatSetup(2, 2, 104, [])
        setup.observe(1, [ship(1, True), ship(2, True)])
        setup.observe(2, [ship(1, True), ship(2)])
        setup.observe(2, [ship(1), ship(2)])
        self.assertFalse(setup.ready)
        setup.observe(2, [ship(1), ship(2, True)])
        self.assertFalse(setup.ready)
        setup.observe(2, [ship(1)])
        self.assertFalse(setup.ready)
        setup.observe(2, [ship(1), ship(2)])
        self.assertTrue(setup.ready)

    def test_unrelated_or_preloaded_scenarios_are_untouched(self):
        commands = [create(1, "marine"), self.admin]
        self.assertIsNone(arena.stage_carriers(self.scen, commands, 104, 4))
        commands.append(create(2))
        before = commands.copy()
        self.assertIsNone(arena.stage_carriers(self.scen, commands, 104, 2))
        for key in ("fights", "use_main_base", "p2_loaded_transports", "p2_natural_units"):
            setattr(self.scen, key, True)
            self.assertIsNone(arena.stage_carriers(self.scen, commands, 104, 4))
            setattr(self.scen, key, False)
        self.assertEqual(commands, before)

    def test_both_fleets_spawn_together_with_native_production(self):
        units = [create(1), create(2), create(1, "tempest")]
        commands = units + [self.admin]
        setup = arena.stage_carriers(self.scen, commands, 16, 4)
        self.assertEqual(commands, [self.admin])
        self.assertEqual(setup.deferred, units)
        self.assertEqual(setup.dispatch, 60)
        condition = {key: arena.opening_condition([ship(1, True)]) for key in ("p1", "p2")}
        setup.verify(64, 64, True, condition)
        condition["p1"]["cooling"] = 1
        with self.assertRaises(ValueError):
            setup.verify(64, 64, True, condition)

    def test_release_time_and_first_observation(self):
        setup = arena.CombatSetup(2, 1, 104, [])
        for ready in (144, 152, 156, 184):
            setup.schedule(ready)
            self.assertEqual(setup.dispatch, 188)
        condition = {key: arena.opening_condition([ship(1)]) for key in ("p1", "p2")}
        setup.verify(192, 192, True, condition)
        for args in ((196, 196, True), (192, None, True), (192, 188, True), (192, 192, False)):
            with self.assertRaises(ValueError):
                setup.verify(*args, condition)
        damaged = ship(1, True)
        damaged.health -= 12
        damaged.shield -= 3
        damaged.weapon_cooldown = 0.5
        values = arena.opening_condition([damaged])
        self.assertEqual(values, {"hp_missing": 15, "cooling": 1, "interceptor_orders": 1})
        for key, value in values.items():
            with self.assertRaises(ValueError):
                setup.verify(192, 192, True, dict(condition, p2=dict(condition["p2"], **{key: value})))
        row = arena.format_stream_jsonl_record({"start_loop": 192, "opening_condition": condition})
        self.assertEqual((row["start_loop"], row["opening_condition"]), (192, condition))
        self.assertNotIn("opening_condition", arena.format_stream_jsonl_record({}))


if __name__ == "__main__":
    unittest.main()
