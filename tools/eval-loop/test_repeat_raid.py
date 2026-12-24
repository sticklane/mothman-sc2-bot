import unittest

from front_drill import check_finish
from repeat_raid import SECOND, SOUTH, WEST, attack_targets, passengers, scenario


class RepeatRaidTests(unittest.TestCase):
    def test_controls_change_only_the_followup(self):
        def attack(name):
            return [
                w
                for w in scenario(name)["front"]
                if not w["ally"] and w["tick"] == SECOND
            ]

        mixed = attack("repeat")
        self.assertEqual([w["kind"] for w in mixed], [109] * 6 + [107] * 3)
        self.assertEqual(attack("melee"), mixed[:6])
        self.assertEqual(attack("guarded"), mixed)
        self.assertEqual([w["kind"] for w in attack("small")], [105, 105])
        for name in ("melee", "flank", "small", "guarded"):
            self.assertEqual(
                [w for w in scenario(name)["front"] if w["tick"] <= 444],
                [w for w in scenario("repeat")["front"] if w["tick"] <= 444],
            )
        self.assertNotEqual(attack("flank"), mixed)

    def test_both_waves_must_hit_the_specified_hall(self):
        spec = scenario("small")
        halls = {SOUTH: 1, WEST: 2}
        orders = [[304, i, 1] for i in range(10, 15)] + [
            [SECOND + 4, 16, 2],
            [SECOND + 4, 17, 2],
        ]
        attack_targets(spec, {"base_targets": orders}, halls)
        for last in ([SECOND + 4, 17, 1], [304, 17, 2]):
            with self.assertRaisesRegex(ValueError, "intended town halls"):
                attack_targets(spec, {"base_targets": [*orders[:-1], last]}, halls)

    def test_recall_requires_a_jump_between_consecutive_frames(self):
        def sample(tick, pos, tag=1):
            return {"tick": tick, "units": [[tag, False, 84, *pos]], "commands": []}

        cast = sample(304, SOUTH)
        cast["commands"] = [{"ability": 3757, "code": 1, "tags": [21]}]
        before, after = sample(384, SOUTH), sample(388, WEST)
        self.assertEqual(passengers([cast, before, after], 21), (304, 388, {1}))
        for invalid in (sample(392, WEST), sample(388, WEST, 2), sample(388, SOUTH)):
            with self.assertRaisesRegex(ValueError, "passengers"):
                passengers([cast, before, invalid], 21)
        for frames in ([before, after], [cast, cast, before, after]):
            with self.assertRaisesRegex(ValueError, "one Recall"):
                passengers(frames, 21)

    def test_early_finish_requires_two_consistent_results_and_opt_in(self):
        host = {"result": "Victory", "end_tick": 2004}
        guest = {"result": "Defeat", "end_tick": 2004}
        check_finish(host, guest, 2016, allow_terminal=True)
        with self.assertRaises(ValueError):
            check_finish(host, guest, 2016)
        for other in (host, dict(guest, end_tick=2000)):
            with self.assertRaises(ValueError):
                check_finish(host, other, 2016, allow_terminal=True)
        with self.assertRaises(ValueError):
            check_finish(host, guest, 1408, allow_terminal=True)
