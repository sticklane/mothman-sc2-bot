import unittest
from importlib.util import find_spec

from recipient_exchange import example
from recipient_value import held_out, study
from recipient_weapons import catalogue, features
from s2clientprotocol import sc2api_pb2 as sc
from test_recipient_exchange import fixture


def observation(tick):
    obs = sc.Observation(game_loop=tick, player_common={"player_id": 1})
    grid = obs.raw_data.map_state.visibility
    grid.size.x = grid.size.y = 16
    grid.bits_per_pixel = 8
    grid.data = bytes([2] * 256)
    return obs


def unit(obs, tag, type_id, x, y, alliance=1, **kwargs):
    return obs.raw_data.units.add(
        tag=tag,
        display_type=1,
        alliance=alliance,
        unit_type=type_id,
        pos={"x": x, "y": y},
        radius=0.5,
        health=20,
        **kwargs,
    )


class RecipientWeaponsTest(unittest.TestCase):
    def setUp(self):
        data = sc.ResponseData()
        tank = data.units.add(unit_id=32, name="SiegeTankSieged")
        cannon = tank.weapons.add(type=1, range=13, damage=40, attacks=1, speed=3)
        cannon.damage_bonus.add(attribute=2, bonus=30)
        data.units.add(unit_id=110, name="Roach", attributes=[2]).weapons.add(
            type=1, range=4, damage=16, attacks=1, speed=2
        )
        data.units.add(unit_id=48, name="Marine")
        data.units.add(unit_id=733, name="DisruptorPhased")
        data.effects.add(effect_id=11, radius=0.5)
        self.data = catalogue(data)

    def test_base_geometry_cooldown_and_splash_use_the_player_view(self):
        previous, now = observation(8), observation(12)
        unit(previous, 1, 32, 1, 4, weapon_cooldown=0).orders.add(
            ability_id=23, target_unit_tag=3
        )
        actor = unit(now, 1, 32, 1, 4, weapon_cooldown=9, engaged_target_tag=3)
        actor.orders.add(ability_id=23, target_unit_tag=3)
        enemy = unit(now, 3, 110, 5, 4, alliance=4, weapon_cooldown=7)
        unit(now, 2, 48, 5, 4.75)
        unit(now, 4, 48, 5, 4.75, is_flying=True)
        unit(now, 5, 110, 5, 5, alliance=4)
        result = features(now, self.data, {1: 3}, previous=previous)
        row = result["actors"][0]
        self.assertEqual(row["attack"][0]["range_margin"], 10)
        self.assertEqual(row["attack"][0]["base_bonus"], 30)
        self.assertEqual(row["return_weapon"][0]["range_margin"], 1)
        self.assertTrue(row["own_cooldown_rose"])
        self.assertTrue(row["own_engaged_on_target"])
        self.assertTrue(row["own_direct_target_persisted"])
        self.assertEqual(
            row["tank_splash"], {"friendly_quarters": 4, "other_hostile_quarters": 2}
        )
        enemy.weapon_cooldown = 0
        enemy.orders.add(ability_id=23, target_unit_tag=2)
        enemy.engaged_target_tag = 2
        self.assertEqual(result, features(now, self.data, {1: 3}, previous=previous))

    def test_fog_snapshots_and_effect_types(self):
        previous, now = observation(8), observation(12)
        unit(now, 1, 32, 1, 4)
        unit(now, 3, 110, 5, 4, alliance=4)
        unit(now, 4, 733, 5, 5, alliance=4).display_type = 2
        unit(now, 5, 733, 1, 5, alliance=4)
        unit(previous, 5, 733, 1, 3, alliance=4)
        grid = now.raw_data.map_state.visibility
        data = bytearray(grid.data)
        data[4 * 16 + 5] = 1
        grid.data = bytes(data)
        now.raw_data.effects.add(effect_id=11, alliance=1).pos.add(x=1, y=4)
        now.raw_data.effects.add(effect_id=6, alliance=4, radius=13).pos.add(x=1, y=4)
        (row,) = features(now, self.data, {1: 3}, previous=previous)["actors"]
        self.assertIsNone(row["return_weapon"])
        self.assertFalse(row["target_visible"])
        (marker,) = row["area_effects"]
        self.assertEqual(
            (marker["kind"], marker["actor_gap"], marker["radius"]),
            ("bile_marker", -0.5, 0.5),
        )
        (projectile,) = row["visible_projectiles"]
        self.assertEqual(projectile["observed_displacement"], 2)
        with self.assertRaisesRegex(ValueError, "precede"):
            features(previous, self.data, {1: 3}, previous=now)

    def test_pair_keeps_old_artifact_compatible_and_checks_new_alignment(self):
        data = fixture()
        self.assertNotIn("weapon_state", example(data))
        hold = data["trials"]["hold"]
        obs = observation(12)
        unit(obs, 1, 32, 0, 0)
        unit(obs, 3, 110, 3, 0, alliance=4)
        state = features(obs, self.data, {1: 3})
        hold["weapon_state"] = state
        self.assertEqual(example(data)["weapon_state"], state)
        state["actors"][0]["target"] = 4
        with self.assertRaisesRegex(ValueError, "paired decision"):
            example(data)

    def model_example(self, formation, distance):
        trial = fixture()
        obs = observation(12)
        unit(obs, 1, 32, 0, 0)
        unit(obs, 3, 110, distance, 0, alliance=4)
        trial["trials"]["hold"]["weapon_state"] = features(obs, self.data, {1: 3})
        row = example(trial)
        row["formation"] = formation
        row["outcomes"]["first"]["16"]["net"] += distance
        return row

    def test_weapon_model_abstains_and_checks_the_capture_clock(self):
        rows = {
            "a": self.model_example("a", 2),
            "a-repeat": self.model_example("a", 3),
            "b": self.model_example("b", 4),
        }
        result = study(rows, "16", weapons=True)
        self.assertIn("abstained", result)
        self.assertEqual((result["formations"], result["fights"]), (2, 3))
        self.assertNotIn("weapons", result)
        rows["a"]["weapon_state"]["previous_tick"] = 13
        with self.assertRaisesRegex(ValueError, "observation"):
            study(rows, "16", weapons=True)

    @unittest.skipUnless(find_spec("numpy"), "needs numpy")
    def test_weapon_model_compares_shared_cohort_and_holds_out_entire_formation(self):
        rows = {
            "a": self.model_example("a", 2),
            "a-repeat": self.model_example("a", 3),
            "b": self.model_example("b", 4),
            "c": self.model_example("c", 5),
            "d": self.model_example("d", 6),
        }
        rows["d"].pop("weapon_state")
        result = study(rows, "16", weapons=True)
        self.assertEqual(result["excluded"]["missing_weapon_state"], 1)
        self.assertEqual(result["fights"], 4)
        self.assertEqual(study(rows, "16")["fights"], 5)
        self.assertEqual(
            [r["path"] for r in result["baseline"]["cases"]],
            [r["path"] for r in result["weapons"]["cases"]],
        )
        rows["a"]["outcomes"]["first"]["16"]["net"] += 1000
        revised = study(rows, "16", weapons=True)
        for key in ("baseline", "weapons", "bounded_baseline", "bounded_weapons"):
            self.assertEqual(
                [r["predicted"] for r in result[key]["cases"] if r["formation"] == "a"],
                [
                    r["predicted"]
                    for r in revised[key]["cases"]
                    if r["formation"] == "a"
                ],
            )

    @unittest.skipUnless(find_spec("numpy"), "needs numpy")
    def test_bounded_model_uses_only_training_feature_and_outcome_ranges(self):
        training = [
            ("a", "a", [0], 0),
            ("b", "b", [1], 10),
            ("c", "c", [2], 20),
        ]
        outlier = [*training, ("d", "d", [1e10], -1e10)]
        boundary = [*training, ("d", "d", [2], 1e10)]
        raw = held_out(outlier)["cases"][-1]
        clipped = held_out(outlier, bounded=True)["cases"][-1]
        self.assertGreater(raw["predicted"], 20)
        self.assertLessEqual(clipped["predicted"], 20)
        self.assertEqual(clipped["features_outside_training_range"], 1)
        self.assertEqual(
            clipped["predicted"],
            held_out(boundary, bounded=True)["cases"][-1]["predicted"],
        )

        within_feature_bounds = [
            ("a", "a", [0, 0], 0),
            ("b", "b", [1, 0], 10),
            ("c", "c", [0, 1], 10),
            ("d", "d", [1, 1], -100),
        ]
        raw = held_out(within_feature_bounds)["cases"][-1]
        clipped = held_out(within_feature_bounds, bounded=True)["cases"][-1]
        self.assertGreater(raw["predicted"], 10)
        self.assertEqual(clipped["predicted"], 10)
        self.assertEqual(clipped["features_outside_training_range"], 0)
