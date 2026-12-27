import unittest
from unittest.mock import patch

from wave_drill import ARRIVALS, compare_wave, contact_report, scenario, stalker_window


class WaveDrillTest(unittest.TestCase):
    def test_intervention_requires_equal_observations_and_orders_until_spawn(self):
        tick = ARRIVALS["early"]
        baseline = [
            {"tick": t, "units": [], "commands": [], "digest": "a"}
            for t in (tick, tick + 4)
        ]
        wave = [dict(f) for f in baseline]
        with self.assertRaises(ValueError):
            compare_wave(baseline, wave, "early")
        wave[1]["units"] = [1]
        self.assertTrue(
            compare_wave(baseline, wave, "early")["same_prefix_through_spawn_request"]
        )
        for key in ("commands", "digest", "units"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                compare_wave(baseline, [wave[0] | {key: "different"}, wave[1]], "early")

    def test_early_and_late_change_only_one_marine_tick(self):
        self.assertIsNone(scenario("unchanged"))
        (first,) = scenario("early")
        (second,) = scenario("late")
        self.assertEqual(first, second | {"tick": ARRIVALS["early"]})
        self.assertEqual(second["tick"], ARRIVALS["late"])
        self.assertEqual((first["kind"], first["count"], first["ally"]), (48, 1, True))

    def test_reports_visible_stalker_and_accepted_local_attack(self):
        marine = [1, False, 48, 36.0, 121.0, 45.0]
        stalker = [2, True, 74, 38.0, 124.0, 154.0]
        frames = [
            {
                "tick": t,
                "units": [marine, stalker],
                "enemy_cells": [(2, 2 if t >= 4 else 0)],
                "commands": [
                    {"code": code, "tags": [1], "ability": 23, "target": 2}
                    for code in (1, 2)
                ]
                if t == 4
                else [],
            }
            for t in range(0, 705, 4)
        ]
        result = contact_report(frames, {"kills": []}, 1, 1)
        self.assertEqual(result["contact"], 4)
        self.assertEqual(result["accepted_target_orders"], {"Stalker": 1})
        self.assertEqual(result["relief_orders"], [[4, 23, 2, None]])
        self.assertEqual(result["relief_within_six_of_stalker"], 4)

    def test_tracks_enemy_survivor_through_fog_and_confirmed_death(self):
        # The operative Terran is player two. The replay records both owners.
        tag = (275 << 18) | 1
        observed_tag = (1 << 32) | tag
        stalker = [observed_tag, True, 74, 38.0, 124.0, 154.0]
        frames = [
            {
                "tick": t,
                "units": [stalker],
                "enemy_cells": [(observed_tag, 2 if t == 4668 else 0)],
            }
            for t in range(0, 5201, 4)
        ]

        def read_replay(_, on_tracker_event):
            born = {
                "_event": "Tracker.SUnitBornEvent",
                "_gameloop": 3795,
                "m_unitTagIndex": 275,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Stalker",
            }
            on_tracker_event(born | {"m_controlPlayerId": 2, "m_unitTagIndex": 276})
            on_tracker_event(born | {"m_controlPlayerId": 1})
            on_tracker_event(
                born | {"_event": "Tracker.SUnitDiedEvent", "_gameloop": 4760}
            )

        with patch("wave_drill.parse", read_replay):
            window = stalker_window(frames, "replay", 2)
        self.assertEqual(len(window[4668]), 1)
        self.assertEqual(window[4668][0]["visible_health_and_shield"], 154.0)
        self.assertTrue(window[4752][0]["alive"])
        self.assertIsNone(window[4752][0]["visible_health_and_shield"])
        self.assertFalse(window[4800][0]["alive"])
        self.assertEqual(window[4800][0]["death"], 4760)
