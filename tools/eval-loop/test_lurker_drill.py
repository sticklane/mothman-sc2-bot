import unittest
from unittest.mock import patch

from lurker_drill import HOME, TORCHES, front, regroup_front, summarize, waves


class LurkerDrill(unittest.TestCase):
    def test_regroup_releases_equal_half_waves_and_keeps_raid_independent(self):
        for army, size in (
            ("marines", 4),
            ("lings", 8),
            ("zealots", 2),
            ("roaches", 2),
        ):
            control = regroup_front(army, TORCHES, 0)["front"]
            raid = regroup_front(army, TORCHES, 6)["front"]
            self.assertEqual(control, raid[:-1])
            self.assertEqual((raid[-1]["tick"], raid[-1]["count"]), (248, 6))
            lead, first, second = control[2:]
            self.assertEqual(first | {"tick": 440}, second)
            self.assertEqual(first["tick"], lead["tick"])
            self.assertEqual(2 * first["count"], size)
            self.assertEqual(lead["count"], size + 2)
            self.assertEqual(first["kind"], lead["kind"])

    def test_overseer_is_the_only_change_within_each_army(self):
        for army, count in (("lings", 78), ("roaches", 27)):
            plain, assisted = (waves(army, enabled) for enabled in (False, True))
            self.assertEqual(sum(w["count"] for w in plain if w["ally"]), count)
            self.assertEqual(plain, [w for w in assisted if w["kind"] != 129])
            self.assertEqual(sum(w["count"] for w in assisted if w["kind"] == 129), 1)

    def test_front_controls_keep_the_same_approach(self):
        default = front("lings", False)["front"]
        self.assertEqual([w["kind"] for w in default], [503, 107, 105, 105, 105])
        self.assertEqual(front("lings", False, lurkers=0)["front"], default[1:])
        self.assertEqual(front("lings", False, lurkers=1)["front"][0]["count"], 1)
        variant = front("lings", True, slow=True, wide=True, raid=True)["front"]
        self.assertEqual(variant[:2], default[:2])
        self.assertEqual([w["kind"] for w in variant[2:4]], [129, 105])
        self.assertFalse(variant[3]["ally"])
        self.assertEqual(variant[3]["count"], 4)
        self.assertEqual([w["tick"] for w in variant[4:]], [40, 240, 440])

        def location(w):
            return HOME[0] + w["dx"], HOME[1] + w["dy"]

        self.assertEqual(location(default[0]), (119, 71))
        self.assertEqual(location(default[-1]), (104, 80))
        self.assertEqual(location(variant[3]), (37, 142))
        self.assertEqual(location(variant[-1]), (100, 75))

    def test_reserve_relocates_part_of_the_same_wave(self):
        for army in ("lings", "zealots", "marines", "stalkers", "roaches"):
            moves = front(army, False, raid=6, reserve=4)["front"]
            original = front(army, False, raid=6)["front"]
            self.assertEqual(moves[2]["count"], 6)
            self.assertFalse(moves[2]["ally"])
            self.assertTrue(moves[-1]["ally"])
            self.assertEqual(moves[-1]["tick"], original[-2]["tick"])
            self.assertEqual(
                moves[-1]["count"] + moves[-3]["count"], original[-2]["count"]
            )
        with self.assertRaises(ValueError):
            front("stalkers", False, reserve=6)

    def test_first_wave_can_leave_before_a_delayed_raid(self):
        args = {"reserve": 4, "reserve_wave": 1, "raid_tick": 440, "field": TORCHES}
        control = front("lings", False, **args)
        trial = front("lings", False, raid=8, **args)
        waves = trial["front"]
        self.assertEqual(control["front"], waves[:2] + waves[3:])
        self.assertEqual((waves[2]["tick"], waves[2]["count"]), (440, 8))
        self.assertEqual(
            [(w["tick"], w["count"]) for w in waves if w["ally"]],
            [(40, 22), (144, 26), (248, 26), (40, 4)],
        )
        x, y = trial["home"]
        self.assertEqual(
            [(x + w["dx"], y + w["dy"]) for w in waves[:4]],
            [(100, 63), (100, 62), (120, 155), (92, 61)],
        )

    def test_multiple_spikes_share_one_frame_and_kill_credit_is_separate(self):
        match = {
            "player_id": 1,
            "siege": {
                "at_opponent": True,
                "anchor": [142.5, 33.5],
                "waves": waves("lings", False),
            },
            "binary_sha256": "build",
            "replay_sha256": "recording",
        }
        rows = [
            [88, 1, "Zergling", 110, 72, "LurkerMPBurrowed", False],
            [88, 1, "Zergling", 111, 72, "Hydralisk", False],
            [88, 2, "Hydralisk", 112, 72, "LurkerMPBurrowed", False],
        ]
        samples = [
            {"tick": 84, "zones": [[12, 1], [9, 4]]},
            {"tick": 88, "zones": [[12, 4], [12, 4]]},
        ]
        with (
            patch("lurker_drill.frames", return_value=samples),
            patch("lurker_drill.replay", return_value={"kills": rows}),
        ):
            event = summarize(match, "lings", False)
            self.assertEqual(event["spine_frames"], 1)
            self.assertEqual(event["first_spines"], 88)
            self.assertEqual(event["burrowed_lurker_frames"], 0)
            self.assertEqual(event["killed_by_spines"], {"Zergling": 1})
            self.assertEqual(event["own_losses"]["losses"], {"Zergling": 2})
            samples.pop()
            with self.assertRaisesRegex(ValueError, "missing spine"):
                summarize(match, "lings", False)
            match["siege"]["anchor"].reverse()
            with self.assertRaisesRegex(ValueError, "different approach"):
                summarize(match, "lings", False)
