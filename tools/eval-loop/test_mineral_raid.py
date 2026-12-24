import unittest

from mineral_raid import CONTACT, NATURAL, outcome, scenario


class TestMineralRaid(unittest.TestCase):
    def test_same_close_contact_different_target_priority(self):
        base = scenario("base-6")
        worker = scenario("workers-6")
        self.assertFalse(base["worker_first"])
        self.assertEqual(worker, base | {"worker_first": True})
        self.assertNotEqual(worker["waves"], scenario("approach-6")["waves"])

    def test_rebuilding_does_not_restore_original_nexus(self):
        host = {
            "player_id": 1,
            "checkpoints": [
                {"tick": CONTACT - 8, "bases": []},
                {"tick": CONTACT + 4, "bases": [{"base": 72, "assigned": 0}]},
                {"tick": CONTACT + 8, "bases": [{"base": 73, "assigned": 9}]},
            ],
        }
        game = {
            "kills": [
                [CONTACT - 1, 1, "Probe"],
                [CONTACT + 2, 1, "Probe"],
                [CONTACT + 3, 2, "Probe"],
            ]
        }
        frames = {
            CONTACT // 4: {"units": [[72, False, 59, *NATURAL]]},
            -1: {"units": [[73, False, 59, *NATURAL]]},
        }
        score = outcome(host, game, frames)
        self.assertFalse(score["natural_survived"])
        self.assertEqual(score["probe_loss_ticks"], [CONTACT + 2])
        self.assertEqual(score["assigned"], [[CONTACT + 4, 0], [CONTACT + 8, None]])
        frames[CONTACT // 4]["units"] = []
        with self.assertRaisesRegex(ValueError, "missing natural"):
            outcome(host, game, frames)
