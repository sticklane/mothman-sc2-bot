import unittest
from copy import deepcopy
from unittest.mock import patch

from battery_review import reaper_volleys, summarize

PROBE_TAG = (1 << 32) | (2 << 18) | 1
BATTERY_TAG = (1 << 32) | (7 << 18) | 3


def unit(tag, kind, x, hp=40, enemy=False):
    return [tag, enemy, kind, x, 10, hp, 0, None]


def report():
    natural = unit(1, 59, 20, 1800)
    pylon = unit(2, 60, 22)
    battery = unit(BATTERY_TAG, 1910, 23)
    stalker = unit(4, 74, 21, 60)
    return {
        "race": "Protoss",
        "opponent": "Terran",
        "guard_expansion": True,
        "expansion_base": 1,
        "player_id": 1,
        "end_tick": 16,
        "study": {
            "frames": [
                {"tick": 0, "commands": []},
                {
                    "tick": 4,
                    "units": [natural, pylon, unit(PROBE_TAG, 84, 20)],
                    "commands": [
                        {
                            "ability": 895,
                            "code": 1,
                            "point": [23, 10],
                            "tags": [PROBE_TAG],
                        }
                    ],
                },
                {
                    "tick": 8,
                    "units": [
                        natural,
                        pylon,
                        battery,
                        stalker,
                        unit(PROBE_TAG, 84, 20, 24),
                        unit(5, 49, 25, enemy=True),
                    ],
                    "batteries": [[BATTERY_TAG, True, 25]],
                    "commands": [],
                },
                {
                    "tick": 12,
                    "units": [
                        natural,
                        pylon,
                        battery,
                        unit(4, 74, 21, 64),
                        unit(PROBE_TAG, 84, 20, 30),
                        unit(5, 49, 25, enemy=True),
                    ],
                    "batteries": [[BATTERY_TAG, True, 20]],
                    "commands": [],
                },
                {
                    "tick": 16,
                    "units": [natural, pylon, battery, unit(5, 49, 25, enemy=True)],
                    "batteries": [[BATTERY_TAG, False, 0]],
                    "commands": [],
                },
            ],
        },
    }


class BatteryReviewTests(unittest.TestCase):
    def test_audits_observed_power_and_recovery_without_attribution(self):
        row = summarize(report())
        self.assertEqual(row["first_contact_tick"], 8)
        self.assertEqual(row["support_orders"][0]["tick"], 4)
        self.assertEqual(
            row["observed_support"][1]["nearest_observed_pylon_distance"], 1
        )
        self.assertEqual(
            row["coverage_through_contact_plus_448"][
                "visible_reaper_without_defender_samples"
            ],
            1,
        )
        self.assertEqual(
            row["recovery_through_contact_plus_448"]["combined_vital_increase_samples"],
            {"probe": 1, "defender": 1},
        )
        self.assertEqual(row["battery_telemetry"]["powered_with_energy_samples"], 2)
        self.assertEqual(row["battery_telemetry"]["max_energy"], 25)
        self.assertIsNone(row["battery_buff_samples"])
        self.assertIsNone(row["tracker_confirmed_battery_telemetry"])
        self.assertEqual(
            row["battery_telemetry"]["first_powered_energy_observation"], 8
        )
        self.assertEqual(row["battery_telemetry"]["first_powered_energy_drop"], 12)
        self.assertEqual(row["battery_telemetry"]["sum_powered_energy_drops"], 5)
        self.assertEqual(row["snapshots"]["8"]["powered_battery_energy"], [25])

    def test_does_not_bridge_an_unpowered_or_missing_energy_reading(self):
        r = report()
        r["study"]["frames"][3]["batteries"] = []
        r["study"]["frames"][4]["batteries"] = [[BATTERY_TAG, True, 1]]
        t = summarize(r)["battery_telemetry"]
        self.assertIsNone(t["first_powered_energy_drop"])
        self.assertEqual(t["sum_powered_energy_drops"], 0)

    def test_older_trace_without_battery_telemetry_stays_unknown(self):
        source = deepcopy(report())
        for f in source["study"]["frames"]:
            f.pop("batteries", None)
        row = summarize(source)
        self.assertEqual(len(row["observed_support"]), 2)
        self.assertIsNone(row["battery_telemetry"])
        self.assertIsNone(row["replay_tracker"])

    @patch("battery_review.replay")
    def test_uses_tracker_for_completion_and_probe_cohort(self, replay):
        birth = {
            "_event": "Tracker.SUnitBornEvent",
            "m_unitTagIndex": 2,
            "m_unitTagRecycle": 1,
            "_gameloop": 0,
            "m_controlPlayerId": 1,
            "m_unitTypeName": b"Probe",
        }
        battery_init = {
            "_event": "Tracker.SUnitInitEvent",
            "m_unitTagIndex": 7,
            "m_unitTagRecycle": 3,
            "_gameloop": 5,
            "m_controlPlayerId": 1,
            "m_unitTypeName": b"ShieldBattery",
        }
        replay.return_value = (
            {
                "buildings": [[5, 1, "ShieldBattery", 23, 10, 9, None, 7]],
                "kills": [[15, 1, "Probe", 20, 10, "Reaper", False]],
            },
            [
                birth,
                battery_init,
                {**battery_init, "_event": "Tracker.SUnitDoneEvent", "_gameloop": 9},
                {**birth, "_event": "Tracker.SUnitDiedEvent", "_gameloop": 15},
            ],
        )
        summary = summarize(report() | {"replay_path": "fixture.SC2Replay"})
        self.assertEqual(
            summary["stalkers_within_six_after_contact"]["powered_samples"], 1
        )
        self.assertIsNone(summary["stalkers_within_six_after_contact"]["longest_gap"])
        absent = report() | {"replay_path": "fixture.SC2Replay", "end_tick": 28}
        frames = absent["study"]["frames"]
        frames[3]["units"][3][3] = 29.01
        for tick in (20, 24, 28):
            frames.append(dict(deepcopy(frames[3]), tick=tick))
        frames[-1]["units"][3][3] = 29
        gaps = summarize(absent)["stalkers_within_six_after_contact"]
        self.assertEqual(gaps["no_stalker_with_visible_reaper_samples"], 3)
        self.assertEqual(gaps["longest_gap"], {"first": 20, "last": 24, "samples": 2})
        row = summary["replay_tracker"]
        self.assertEqual(row["buildings"][0]["completed"], 9)
        self.assertEqual(row["contact_probe_cohort"]["tracked_at_contact"], 1)
        self.assertEqual(row["contact_probe_cohort"]["surviving_at_end"], 0)
        self.assertIsNone(row["contact_probe_cohort"]["surviving_at_plus_448"])
        telemetry = summary["tracker_confirmed_battery_telemetry"]
        self.assertEqual(telemetry["tracker_matched_samples"], 3)
        self.assertEqual(telemetry["without_completion_by_sample"], 1)
        self.assertEqual(telemetry["completed_samples"], 2)
        self.assertEqual(telemetry["positive_energy_samples"], 1)
        self.assertEqual(telemetry["max_energy"], 20)
        self.assertEqual(
            summary["snapshots"]["8"]["completed_powered_battery_energy"], []
        )

        approach = summary["stalker_approaches"][0]
        self.assertEqual(
            approach["first_within_six_of_powered_completed_battery"]["tick"], 12
        )
        self.assertEqual(
            approach["first_frame_without_stalker_after_last_observation"], 16
        )

    def test_stalker_routes_and_vital_drops_do_not_bridge_missing_samples(self):
        source = report()
        frames = source["study"]["frames"]
        command = {
            "ability": 23,
            "code": 1,
            "source": 2,
            "tags": [4],
            "point": [23, 10],
            "target": None,
            "queue": False,
        }
        frames[1]["units"].append(unit(4, 74, 10, 70))
        frames[1]["commands"].append(command)
        frames[2]["commands"].append(command)
        frames[3]["units"] = [u for u in frames[3]["units"] if u[0] != 4]
        frames[4]["units"].append(unit(4, 74, 22, 20))
        row = summarize(source)["stalker_approaches"][0]
        self.assertEqual(
            row["first_accepted_orders"],
            [
                {
                    "tick": 4,
                    "ability": 23,
                    "source": 2,
                    "point": [23, 10],
                    "target": None,
                    "queue": False,
                }
            ],
        )
        self.assertEqual(row["first_vital_drop_before_or_at_entry"]["tick"], 8)
        self.assertEqual(
            row["internal_observation_gaps"], [{"from_tick": 12, "through_tick": 12}]
        )
        self.assertEqual(row["closest_observed_battery"]["center_distance"], 1)
        self.assertIsNone(row["first_within_six_of_powered_completed_battery"])
        self.assertEqual(row["last_observation"]["health_plus_shields"], 20)
        self.assertIsNone(row["first_frame_without_stalker_after_last_observation"])

    def test_reaper_volleys_groups_unique_low_vital_rises_and_keeps_unknowns(self):
        def sample(tick, cooldowns, hp, targets):
            stalkers = []
            for tag, cd, target in zip((1, 2, 3), cooldowns, targets, strict=True):
                row = unit(tag, 74, 22)
                row[6:] = [cd, target]
                stalkers.append(row)
            return {
                "tick": tick,
                "units": [*stalkers, stalkers[0], unit(9, 49, 24, hp, enemy=True)],
            }

        rows = [
            sample(4, [0, 0, 0], 18, [9, 9, None]),
            sample(8, [20, 0, 20], 13, [9, 9, None]),
            sample(12, [16, 20, 16], 11, [9, 9, None]),
            sample(16, [12, 16, 12], 11, [9, 9, None]),
            sample(24, [20, 20, 20], 10, [9, 9, None]),
        ]
        result = reaper_volleys(rows, (20, 10), 8)
        self.assertEqual(result["visible_local_reaper_rises"], 2)
        self.assertEqual(result["unknown_target_rises"], 1)
        self.assertEqual(result["unavailable_comparisons"], 3)
        self.assertEqual(result["rises"][0]["previous_target_vitals"], 18)
        self.assertEqual(
            result["possible_wasted_volley_groups"],
            [
                {
                    "reaper_tag": 9,
                    "samples": [
                        {"tick": 8, "stalker_tag": 1, "target_vitals": 13},
                        {"tick": 12, "stalker_tag": 2, "target_vitals": 11},
                    ],
                }
            ],
        )
        # Even two adjacent changes on one actor cannot be a joint volley.
        alone = [rows[0], rows[1], sample(12, [21, 0, 16], 8, [9, 9, None])]
        solo = reaper_volleys(alone, (20, 10), 8)
        self.assertEqual(solo["visible_local_reaper_rises"], 2)
        self.assertFalse(solo["possible_wasted_volley_groups"])
        self.assertIsNone(reaper_volleys(rows, (20, 10), None))
