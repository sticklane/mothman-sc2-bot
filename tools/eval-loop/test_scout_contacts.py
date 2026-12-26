import unittest

from replay_commands import COMMAND, TARGETS
from scout_contacts import STOP, WINDOW, observations, snapshot_targets, summary


class ScoutContactsTest(unittest.TestCase):
    def test_observations_respect_form_side_window_and_evidence_channel(self):
        index = {
            "units": {
                "1": [2, 0, "Hatchery", 0, 0, None, []],
                "2": [2, 10, "Drone", 0, 0, None, [[100, "SpawningPool"]]],
                "3": [2, 0, "Roach", 0, 0, None, []],
                "4": [1, 0, "Marine", 0, 0, None, []],
            },
            "events": [
                [1, "target", 1, None, 2],
                [12, "target", 1, None, 2],
                [14, "target", 1, None, 2],
                [101, "target", 1, None, 2],
                [201, "target", 1, None, 1],
                [202, "target", 1, None, 4],
                [203, "target", 2, None, 3],
                [WINDOW, "kill", 1, None, 3],
                [STOP, "kill", 1, None, 1],
            ],
        }
        windows, first = observations(index, 1)
        self.assertEqual(
            windows,
            {
                ("target", "economy"): {0},
                ("target", "production"): {0},
                ("kill", "army"): {1},
            },
        )
        self.assertEqual(
            first,
            {
                ("target", "economy"): 12,
                ("target", "production"): 101,
                ("kill", "army"): WINDOW,
            },
        )

    def test_client_snapshot_requires_mapped_issuer_and_opposing_owner(self):
        def event(tick, user, owner, target_tag, kind=COMMAND):
            target = {
                "m_snapshotControlPlayerId": owner,
                "m_snapshotUnitLink": 87,
                "m_tag": target_tag,
            }
            return {
                "_event": kind,
                "_gameloop": tick,
                "_userid": {"m_userId": user},
                "m_data": {"TargetUnit": target},
                "m_abil": None,
                "m_target": target,
            }

        update = next(kind for kind, data in TARGETS.items() if data == "TargetUnit")
        rows = [
            event(1, 4, 1, 101),
            event(2, 4, 1, 102, update),
            event(3, 4, 2, 103),
            event(4, 9, 1, 104),
            event(5, 4, 1, 0),
            event(STOP, 4, 1, 105),
        ]
        self.assertEqual(
            list(snapshot_targets(rows, {4: 2, 6: 1})),
            [
                (1, "target", 2, None, 101),
                (2, "target", 2, None, 102),
            ],
        )

    def test_missing_commands_exclude_only_target_denominator(self):
        rows = [
            {"sha": "a", "orders": False, "windows": {}, "first": {}},
            {"sha": "b", "orders": True, "windows": {}, "first": {}},
        ]
        result = summary(rows)
        self.assertEqual(result["kill"]["army"]["eligible_windows"], 20)
        self.assertEqual(result["target"]["army"]["eligible_windows"], 10)
        self.assertEqual(result["target"]["army"]["any_sides"], 0)


if __name__ == "__main__":
    unittest.main()
