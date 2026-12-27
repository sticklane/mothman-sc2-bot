from types import SimpleNamespace as NS
import unittest

from test_live_dual import arena


def command(owner, name):
    return NS(create_unit=NS(owner=owner, unit_type=arena.UNIT_IDS[name], quantity=1),
              HasField=lambda name: name == "create_unit")


def unit(name, hp=100, cooldown=0):
    return NS(unit_type=arena.UNIT_IDS[name], health=hp, health_max=100,
              shield=0, shield_max=0, weapon_cooldown=cooldown, orders=[])


class MixedCarrierStart(unittest.TestCase):
    def setUp(self):
        self.marine = command(1, "marine")
        self.stalker = command(2, "stalker")
        self.carrier = command(2, "carrier")
        self.administrative = NS(HasField=lambda field: False)
        self.scen = NS(fights=[object(), object()])

    def test_all_fronts_wait_together_with_native_interceptors(self):
        actors = [self.marine, self.carrier, self.stalker]
        commands = [*actors, self.administrative]
        setup = arena.stage_carrier_opening(self.scen, commands, 84, 4)
        self.assertEqual(commands, [self.administrative])
        self.assertEqual(setup.deferred, actors)
        self.assertEqual((setup.owner, setup.dispatch), (0, 124))
        self.assertFalse(setup.playable.is_set())

    def test_non_four_loop_mixed_setup_does_not_stage_an_isolated_refill(self):
        commands = [self.marine, self.carrier, self.stalker, self.administrative]
        self.assertIsNone(arena.stage_carrier_opening(self.scen, commands, 84, 2))
        self.assertEqual(commands, [self.marine, self.carrier, self.stalker, self.administrative])

    def test_other_carrier_setups_still_refill_an_isolated_fleet(self):
        no_other_setup = {k: False for k in (
            "fights", "p2_breach", "use_main_base", "use_p2_main_base", "p1_starter_buildings",
            "p1_loaded_transports", "p2_loaded_transports", "p1_natural_units", "p2_natural_units",
        )}
        commands = [self.marine, self.carrier, self.stalker, self.administrative]
        setup = arena.stage_carrier_opening(NS(**no_other_setup), commands, 84, 4)
        self.assertEqual((setup.owner, setup.count, setup.dispatch), (2, 1, None))
        self.assertEqual(commands, [self.carrier, self.administrative])
        self.assertEqual(setup.deferred, [self.marine, self.stalker])

    def test_same_total_cannot_hide_the_missing_unit_type(self):
        plan = [("marine", 2, 0, 0)]
        self.assertEqual(arena.opening_roster_shortfall(plan, [unit("marine"), unit("scv")]),
                         {"marine": 1})
        self.assertEqual(arena.opening_roster_shortfall(plan, [unit("marine"), unit("marine"), unit("scv")]),
                         {})

    def test_start_cannot_advance_on_damage_or_stale_observation(self):
        commands = [self.marine, self.carrier, self.stalker]
        setup = arena.stage_carrier_opening(self.scen, commands, 84, 4)
        fresh = {side: arena.opening_condition([unit("marine")]) for side in ("p1", "p2")}
        setup.verify(128, 128, True, fresh)
        for args in ((128, 124, True, fresh), (128, 128, False, fresh),
                     (128, 128, True, fresh | {"p2": arena.opening_condition([unit("stalker", hp=80)])})):
            with self.assertRaisesRegex(ValueError, "Contaminated combat start"):
                setup.verify(*args)


if __name__ == "__main__":
    unittest.main()
