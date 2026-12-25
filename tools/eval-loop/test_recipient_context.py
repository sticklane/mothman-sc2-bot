import unittest
from copy import deepcopy

from recipient_context import KEYS, vector
from recipient_exchange import features
from recipient_weapons import catalogue
from recipient_weapons import features as weapon_features
from s2clientprotocol import sc2api_pb2 as sc
from test_recipient_exchange import fixture
from test_recipient_weapons import observation, unit


class ContextTest(unittest.TestCase):
    def setUp(self):
        self.hold = fixture()["trials"]["hold"]
        self.frames = self.hold["frames"]

    def context(self, t):
        return features(self.hold, t, [1])[0]["context"]

    def test_two_sided_formation_and_full_surround(self):
        # Around a target at (3,0), allies occupy the four cardinal directions.
        self.hold["ours"].extend([4, 5])
        f = self.frames[0]
        f[2][2:4] = [3, 3]
        f[4] = [10, 0, 6, 0, None]
        f[5] = [10, 0, 3, -3, None]
        c = self.context(0)
        self.assertAlmostEqual(c["surround_target"], 0.75)
        self.assertEqual(c["surround_actor"], 0)
        self.assertEqual(c["wing_depth"], 3)
        f[5][2:4] = [50, 50]
        self.assertIsNone(self.context(0)["wing_depth"])
        f[3][2:4] = f[1][2:4]
        self.assertIsNone(self.context(0)["surround_target"])

    def test_step_while_reloading_then_rejoin_and_take_damage(self):
        self.frames[8][1] = [46, 10, 0, 0, 3]
        self.frames[12][1] = [47, 6, -0.75, 0, None]
        self.frames[16][1] = [46, 2, -0.25, 0, 3]
        c = self.context(16)
        self.assertEqual(c["damage_taken"], 5)
        self.assertEqual(c["cooldown_rises"], 1)
        self.assertEqual(c["loops_since_rise"], 8)
        self.assertEqual(c["reload_backstep"], 0.75)
        self.assertTrue(c["rejoined"])
        self.assertEqual(c["order_changes"], 2)
        self.assertEqual(c["target_persistence"], 0)
        self.assertEqual(c["history_loops"], 16)
        self.assertEqual(self.context(52)["history_loops"], 32)

    def test_enemy_motion_alone_is_not_a_pullback(self):
        self.frames[12][3][2] = 5
        self.assertEqual(self.context(12)["reload_backstep"], 0)
        self.assertEqual(self.context(12)["enemy_approach"], -2)
        self.frames[8].pop(1)
        now = self.context(12)
        self.assertEqual(now["history_loops"], 0)
        self.assertIsNone(now["cooldown_rises"])
        self.assertIsNone(now["reload_backstep"])

    def test_visibility_breaks_tracks_and_no_future_information(self):
        self.hold["visible_foes"] = {0: [3], 4: [], 8: [3]}
        now = self.context(8)
        self.assertIsNone(now["target_damage"])
        self.assertIsNone(now["enemy_approach"])
        self.assertIsNone(now["reload_backstep"])
        self.frames[4][3] = [9999, 9999, 55, 55, 1]
        self.frames[12][1][0] = 0
        self.assertEqual(self.context(8), now)
        with self.assertRaisesRegex(ValueError, "missing enemy target"):
            self.context(4)

    def test_reflection_permutation_and_missing_history(self):
        a = features(self.hold, 0, [1])
        self.frames[0][2][3] = 1
        b = features(self.hold, 0, [1])
        self.hold["ours"].reverse()
        self.frames[0][2][3] = -1
        c = features(self.hold, 0, [1])
        for old, new in zip(vector(b), vector(c), strict=True):
            self.assertAlmostEqual(old, new)
        self.assertEqual(vector(a + b), vector(b + a))
        index = 2 * KEYS.index("damage_taken")
        self.assertEqual(vector(a)[index : index + 2], [0, 0])
        self.assertEqual(vector(features(self.hold, 4, [1]))[index : index + 2], [1, 0])

    def test_step_clearance_and_return_fire_from_raw_view(self):
        data = sc.ResponseData()
        for type_id, reach in [(1, 5), (2, 4)]:
            kind = data.units.add(unit_id=type_id)
            kind.weapons.add(type=1, range=reach, damage=5, attacks=1)
        obs = observation(8)
        unit(obs, 1, 1, 5.25, 5.25)
        unit(obs, 3, 2, 10.25, 5.25, alliance=4)
        unit(obs, 4, 1, 4.25, 5.25, is_flying=True)
        static = catalogue(data)
        pathing = deepcopy(obs.raw_data.map_state.visibility)

        def get(grid=None):
            return weapon_features(obs, static, {1: 3}, pathing=grid)["actors"][0]

        row = get()
        self.assertEqual(row["visible_enemies_in_base_reach"], 1)
        step = row["steps"][1]
        self.assertIsNone(step["terrain_blocked"])
        self.assertEqual(step["visible_blockers"], 0)
        self.assertEqual(step["enemies_in_base_reach"], 0)
        self.assertTrue(step["target_in_base_reach"])
        cells = bytearray(pathing.data)
        cells[5 * 16 + 4] = 0
        pathing.data = bytes(cells)
        unit(obs, 5, 1, 4.25, 5.25)
        step = get(pathing)["steps"][1]
        self.assertTrue(step["terrain_blocked"])
        self.assertEqual(step["visible_blockers"], 1)
        obs.raw_data.units[-1].display_type = 2
        self.assertEqual(get(pathing)["steps"][1]["visible_blockers"], 0)
        static[0][1].movement_speed = 0
        self.assertEqual(get(pathing)["steps"], [])
