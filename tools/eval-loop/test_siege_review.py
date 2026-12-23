import unittest
from types import SimpleNamespace
from unittest.mock import patch

from siege_review import EndTracker, compare, construction_status, first_change, trace


def frame(tick, commands=None):
    return {
        "tick": tick,
        "digest": str(tick),
        "neutral_tags": "a",
        "commands": commands or [],
        "units": [[100, False, 45, 0, 0, 45, 0, None]],
    }


def attack(tags, *, x=30, queue="false", code=1):
    return {
        "source": 2,
        "ability": 23,
        "tags": tags,
        "target": None,
        "code": code,
        "action": (
            f"UnitCommand {{ ability: 23, target: Point {{ x: {x}, y: 5 }}, "
            f"tags: {tags}, queue: {queue} }}"
        ),
    }


class SiegeReview(unittest.TestCase):
    def test_steady_requires_an_active_reloading_unit_switching_target(self):
        def order(tags):
            return {
                **attack(tags),
                "target": 12,
                "action": f"UnitCommand {{ ability: 23, target: Unit(12), tags: {tags}, queue: false }}",
            }

        def compare_orders(cooldown, old, new, start=4):
            a = frame(4, [order([100, 101])])
            a["units"] = [
                [100, False, 48, 4, 5, 45, cooldown, old],
                [101, False, 48, 5, 6, 45, 0, 12],
            ]
            b = {**a, "commands": new}
            return first_change({4: a}, {4: b}, start, 4, steady=True)

        self.assertEqual(compare_orders(3, 11, [])["tick"], 4)
        self.assertEqual(
            compare_orders(3, 11, [order([101])])["steady"], [order([101])]
        )
        for args in [
            (0, 11, []),
            (3, 12, []),
            (3, None, []),
            (3, 11, [order([102])]),
            (3, 11, [], 8),
        ]:
            with self.assertRaises(ValueError):
                compare_orders(*args)

    def test_reserve_comparison_accepts_pre_wave_reduction_without_unit_samples(self):
        common = {
            "map": "Map",
            "map_sha256": "map",
            "binary_sha256": "binary",
            "seed": 42,
            "player_id": 1,
            "end_tick": 16,
            "loop_limit": 16,
            "result": "Limit",
        }
        siege = {
            "home": [1.5, 1.5],
            "waves": [{"tick": 12}],
            "shelter": True,
            "recall": True,
        }
        runs = []
        for enabled, tags in ((False, [10, 20]), (True, [20])):
            frames = [frame(t) for t in (0, 4, 8, 12, 16)]
            frames[1]["commands"] = [attack(tags)]
            del frames[0]["units"], frames[1]["units"]
            runs.append(
                dict(
                    common,
                    siege=dict(siege, reserve=enabled),
                    study={
                        "start": 8,
                        "frames": frames,
                    },
                )
            )
        game = {
            "patch": "4",
            "build": 1,
            "map": "Map",
            "speed": 1,
            "bases": {"1": ["T", 1, 1]},
            "result": [0, 0],
            "kills": [],
        }
        with (
            patch("siege_review.replay", return_value=game),
            patch("siege_review.end_state"),
        ):
            result = compare(*runs, reserve=True)
            self.assertEqual(result["change"]["tick"], 4)
            self.assertEqual(result["change"]["reserve"], [attack([20])])
            self.assertTrue(result["shelter"])
            self.assertTrue(result["recall"])
            runs[1]["siege"]["shelter"] = False
            with self.assertRaisesRegex(ValueError, "shelter"):
                compare(*runs, reserve=True)

    def test_reserve_removes_orders_but_rejects_additions_and_local_attacks(self):
        command = attack([10, 20])
        other = {"source": None, "ability": None, "tags": [], "target": None, "code": 1}

        def change(before, after):
            return first_change(
                {4: frame(4, before)},
                {4: frame(4, after)},
                8,
                4,
                reserve=True,
                home=(0.0, 0.0),
            )

        self.assertEqual(change([command, other], [other])["reserve"], [])
        for before, after in (
            ([command], [attack([10, 30])]),
            ([command], [attack([10], x=40)]),
            ([attack([10], x=1)], []),
            ([attack([10], queue="true")], []),
            ([attack([10], code=5)], []),
            ([other, command], []),
        ):
            with (
                self.subTest(before=before, after=after),
                self.assertRaisesRegex(ValueError, "outbound"),
            ):
                change(before, after)

    def test_recall_must_match_and_older_records_default_to_off(self):
        siege = {"home": [1.5, 1.5], "waves": [{"tick": 4}]}
        common = {
            "map": "Map",
            "map_sha256": "map",
            "binary_sha256": "binary",
            "seed": 42,
            "player_id": 1,
            "end_tick": 8,
            "loop_limit": 8,
            "result": "Limit",
            "study": {"start": 4, "frames": [frame(0), frame(4), frame(8)]},
        }
        base = dict(common, siege=dict(siege, shelter=False))
        shelter = dict(common, siege=dict(siege, shelter=True, recall=True))
        with self.assertRaisesRegex(ValueError, "recall"):
            compare(base, shelter)
        game = {
            "patch": "4",
            "build": 1,
            "map": "Map",
            "speed": 1,
            "bases": {"1": ["T", 1, 1]},
            "result": [0, 0],
            "kills": [],
        }
        shelter["siege"]["recall"] = False
        with (
            patch("siege_review.replay", return_value=game),
            patch("siege_review.end_state"),
        ):
            self.assertIsNone(compare(base, shelter)["change"]["tick"])
            base["siege"]["recall"] = shelter["siege"]["recall"] = True
            self.assertIsNone(compare(base, shelter)["change"]["tick"])
            for side in (base, shelter):
                side["loop_limit"] = side["end_tick"] = 12
                side["study"] = {
                    "start": 4,
                    "frames": [frame(t) for t in (0, 4, 8, 12)],
                }
                side["siege"]["waves"] = [{"tick": 8}]
            self.assertEqual(compare(base, shelter)["start"], 4)
            shelter["study"]["frames"][1]["commands"] = [
                {"source": 1, "ability": 321, "tags": [100], "code": 1}
            ]
            with self.assertRaisesRegex(ValueError, "accepted construction"):
                compare(base, shelter)

    def test_recall_comparison_requires_an_accepted_point_attack(self):
        order = {
            "source": 2,
            "ability": 23,
            "tags": [12],
            "target": None,
            "action": "UnitCommand { target: Point { x: 2, y: 5 }, queue: false }",
            "code": 1,
        }
        old = {4: frame(4)}
        new = {4: frame(4, [order])}
        self.assertEqual(first_change(old, new, 4, 4, recall=True)["recall"], [order])
        order["target"] = 15
        with self.assertRaisesRegex(ValueError, "army attack"):
            first_change(old, new, 4, 4, recall=True)

    def test_changed_construction_and_unchanged_pair(self):
        order = {"source": 1, "ability": 321, "tags": [100], "code": 1}
        base = {0: frame(0), 4: frame(4, [order]), 8: frame(8)}
        shelter = {0: frame(0), 4: frame(4), 8: frame(8)}
        self.assertEqual(first_change(base, shelter, 4, 8)["tick"], 4)
        self.assertIsNone(first_change(base, base, 4, 8)["tick"])
        shelter[4]["digest"] = "unmatched"
        with self.assertRaisesRegex(ValueError, "observation changed"):
            first_change(base, shelter, 4, 8)

    def test_first_changed_rejected_order_and_army_order_are_invalid(self):
        for ability, code in [(321, 40), (560, 1)]:
            order = {"source": 1, "ability": ability, "tags": [100], "code": code}
            with self.assertRaisesRegex(ValueError, "accepted construction"):
                first_change({4: frame(4)}, {4: frame(4, [order])}, 4, 4)

    def test_terminal_can_end_between_four_tick_steps(self):
        match = {
            "study": {"start": 4, "frames": [frame(0), frame(4), frame(7)]},
            "loop_limit": 12,
            "end_tick": 7,
            "result": "Victory",
        }
        self.assertEqual(list(trace(match)), [0, 4, 7])
        match["end_tick"] = 8
        with self.assertRaisesRegex(ValueError, "missing final observation"):
            trace(match)

    def test_construction_status_separates_losses_and_survivors(self):
        row = SimpleNamespace(tag=(1, 2), start=4, done=None, death=12, credit="own")
        self.assertEqual(construction_status(row, {(1, 2): [8]}), "canceled_unfinished")
        self.assertEqual(construction_status(row, {}), "unfinished_removed_own")
        row.credit = "enemy"
        self.assertEqual(construction_status(row, {}), "enemy_destroyed_unfinished")
        row.death = None
        self.assertEqual(construction_status(row, {}), "unfinished_surviving")
        row.done = 10
        self.assertEqual(construction_status(row, {}), "complete_surviving")

    def test_worker_tracker_counts_live_workers_through_morph_and_recycle(self):
        tracker = EndTracker(1, 12)
        tag = {"m_unitTagIndex": 1, "m_unitTagRecycle": 1}
        common = dict(_gameloop=0, m_controlPlayerId=1, **tag)
        tracker.observe(dict(common, _event="SUnitBornEvent", m_unitTypeName=b"Drone"))
        self.assertEqual(len(tracker.workers), 1)
        tracker.observe(
            dict(common, _event="SUnitTypeChangeEvent", m_unitTypeName=b"DroneBurrowed")
        )
        self.assertEqual(len(tracker.workers), 1)
        tracker.observe(
            dict(common, _event="SUnitTypeChangeEvent", m_unitTypeName=b"Extractor")
        )
        self.assertEqual(len(tracker.workers), 0)
