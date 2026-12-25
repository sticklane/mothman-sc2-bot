import unittest

from defender_timing import compare_timing, evidence


def arm(ability, unit, ordered, ready, *, losses=(), extra=()):
    producer = 9
    frames = [
        {
            "tick": tick,
            "commands": [{"ability": command, "code": 1, "tags": [2**32 + producer]}],
        }
        for tick, command in [(ordered, ability), *extra]
    ]
    game = {
        "player_id": 1,
        "end_tick": 160,
        "study": {"frames": sorted(frames, key=lambda row: row["tick"])},
        "losses": [{"tick": tick} for tick in losses],
    }
    events = [
        (0, "SUnitInitEvent", producer, 1, "Barracks", None),
        (ready, "SUnitBornEvent", 18, 1, unit, producer),
    ]
    return game, events


class DefenderTimingTests(unittest.TestCase):
    def test_birth_links_to_accepted_order_from_actual_producer(self):
        game, events = arm(560, "Marine", 40, 80)
        first, _ = evidence(game, events)
        self.assertEqual(
            first,
            {
                "unit": "Marine",
                "producer": "Barracks",
                "producer_tag": 9,
                "order_tick": 40,
                "ready_tick": 80,
            },
        )
        game["study"]["frames"][0]["commands"][0]["tags"] = [10]
        first, _ = evidence(game, events)
        self.assertIsNone(first["order_tick"])

    def test_switch_can_meet_quiet_deadline_and_later_resume(self):
        quiet = arm(560, "Marine", 40, 80, extra=[(116, 560)])
        switched = arm(561, "Reaper", 48, 76, losses=[44, 100], extra=[(132, 560)])
        records = compare_timing(*zip(quiet, switched))
        changed = records["arms"][1]
        self.assertTrue(changed["ready_by_quiet_tick"])
        self.assertTrue(changed["different_first_unit"])
        self.assertEqual(changed["ready_delta_loops"], -4)
        self.assertEqual(
            [row["status"] for row in changed["interruptions"]],
            ["different_unit_ordered", "same_unit_ordered_late"],
        )

    def test_retained_pending_order_is_not_a_missed_commitment(self):
        quiet = arm(560, "Marine", 40, 80)
        disturbed = arm(560, "Marine", 40, 84, losses=[48])
        changed = compare_timing(*zip(quiet, disturbed))["arms"][1]
        self.assertFalse(changed["ready_by_quiet_tick"])
        self.assertEqual(
            changed["interruptions"][0]["status"], "pending_order_completed"
        )
