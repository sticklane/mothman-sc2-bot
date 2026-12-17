"""Exercise the arena proxy against actual SC2 protocol messages."""

import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from opening_trial import OpeningTrial

try:
    from s2clientprotocol import sc2api_pb2 as sc
except ImportError:
    sc = None


@unittest.skipUnless(sc, "needs s2clientprotocol")
class OpeningTest(unittest.TestCase):
    terrain = SimpleNamespace(w=200, h=200, is_pathable=lambda *args, **kwargs: True)

    def game(self, arm, shift=0, extra_enemy=None, hp=40, cooldown=0):
        obs = sc.Observation(game_loop=20)
        for tag, x in enumerate((38, 40, 46), start=1):
            u = obs.raw_data.units.add(
                tag=tag + shift,
                alliance=1 if tag < 3 else 4,
                unit_type=48,
                health=hp,
                health_max=45,
                display_type=1,
                weapon_cooldown=cooldown,
            )
            u.pos.x, u.pos.y = x, 40
        if extra_enemy:
            extra = obs.raw_data.units.add(
                tag=4 + shift, alliance=4, unit_type=48, display_type=extra_enemy
            )
            extra.pos.x, extra.pos.y = 30, 40
        trial = OpeningTrial(arm, 20, 4)
        trial.setup(obs.raw_data.units[:2], obs.raw_data.units[2:], 20)
        trial.observe(obs, {48})
        actions = sc.RequestAction().actions
        actions.add().action_raw.camera_move.center_world_space.x = 36
        cmd = actions.add().action_raw.unit_command
        cmd.unit_tags.extend([shift + 2, shift + 1])
        cmd.ability_id = 23
        cmd.target_unit_tag = shift + 3
        return trial, obs, actions, cmd

    def test_timing_selection_and_receipt(self):
        trial, obs, actions, cmd = self.game("retreat")
        camera = actions[0].SerializeToString()
        trial.substitute(actions, self.terrain)
        self.assertEqual(actions[0].SerializeToString(), camera)
        self.assertEqual(list(cmd.unit_tags), [2, 1])
        self.assertFalse(cmd.HasField("target_unit_tag"))
        self.assertEqual((cmd.ability_id, cmd.target_world_space_pos.x), (16, 32))
        trial.receipt([1, 1])
        self.assertTrue(trial.row["accepted"])
        self.assertFalse(trial.row["observed"])
        obs.game_loop += 4
        for u in obs.raw_data.units[:2]:
            u.pos.x -= 1
            order = u.orders.add(ability_id=16)
            order.target_world_space_pos.x = 32 if u.tag == 1 else 35
            order.target_world_space_pos.y = 40
        trial.observe(obs, {48})
        self.assertEqual(trial.row["observed"], [1])
        self.assertEqual(trial.row["advance"], -1)
        cmd.ability_id = 23
        trial.substitute(actions, self.terrain)
        self.assertEqual(cmd.ability_id, 23)

    def test_new_tag_numbers_same_state_and_rejected_order(self):
        def run(arm, shift, **kwargs):
            trial, _, actions, _ = self.game(arm, shift, **kwargs)
            trial.substitute(actions, self.terrain)
            trial.receipt([1, 3])
            self.assertFalse(trial.row["accepted"])
            return trial.row

        a = run("attack", 0)
        self.assertEqual(a["target"], [46, 40])
        self.assertEqual(a["start_sha256"], run("retreat", 100)["start_sha256"])
        for changed in ({"hp": 38}, {"cooldown": 2}):
            self.assertNotEqual(
                a["start_sha256"], run("retreat", 1, **changed)["start_sha256"]
            )

    def test_repeated_order_is_not_execution_evidence(self):
        trial, obs, actions, _cmd = self.game("retreat")
        trial.substitute(actions, self.terrain)
        trial.receipt([1, 1])
        trial.substitute(actions, self.terrain)
        obs.game_loop += 4
        u = obs.raw_data.units[0]
        order = u.orders.add(ability_id=16)
        order.target_world_space_pos.x = 32
        order.target_world_space_pos.y = 40
        trial.observe(obs, {48})
        self.assertEqual(trial.row["observed"], [])

    def test_visible_front_only(self):
        for display in (1, 2):
            trial, _, actions, cmd = self.game("retreat", extra_enemy=display)
            trial.substitute(actions, self.terrain)
            self.assertEqual(cmd.ability_id, 23 if display == 1 else 16)
            if display == 2:
                self.assertEqual(len(trial.row["inputs"]["visible"]), 1)
                self.assertNotIn("enemy", trial.row["inputs"])

    def test_skip_conflicts_stale_observations_and_obstacles(self):
        for reason in ("spell", "queue", "delayed", "conflict", "blocked"):
            trial, obs, actions, cmd = self.game("retreat")
            terrain = self.terrain
            if reason == "spell":
                cmd.ability_id = 74
            if reason == "queue":
                cmd.queue_command = True
            if reason == "delayed":
                obs.game_loop += 4
                trial.observe(obs, {48})
            if reason == "conflict":
                actions.add().action_raw.unit_command.unit_tags.append(1)
            if reason == "blocked":
                terrain = SimpleNamespace(is_pathable=lambda x, y, margin: x != 35)
            original = cmd.SerializeToString()
            trial.substitute(actions, terrain)
            self.assertIn("skipped", trial.row)
            self.assertEqual(original, cmd.SerializeToString())


if __name__ == "__main__":
    unittest.main()
