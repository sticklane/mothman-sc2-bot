import unittest
from unittest.mock import patch

from lurker_drill import summarize, waves


class LurkerDrill(unittest.TestCase):
    def test_overseer_is_the_only_change_within_each_army(self):
        for army, count in (("lings", 78), ("roaches", 27)):
            plain, assisted = (waves(army, enabled) for enabled in (False, True))
            self.assertEqual(sum(w["count"] for w in plain if w["ally"]), count)
            self.assertEqual(plain, [w for w in assisted if w["kind"] != 129])
            self.assertEqual(sum(w["count"] for w in assisted if w["kind"] == 129), 1)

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
