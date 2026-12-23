import copy
import json
import unittest

from book_review import CATALOG, review


class BookReviewTest(unittest.TestCase):
    def setUp(self):
        opening = "zvp-12pool-ling-flood"
        catalog = json.loads(CATALOG.read_text())
        book = next(book for book in catalog["books"] if book["id"] == opening)
        drone = {"ability": 1342, "code": 1, "tags": [12], "queue": False}
        reject = {"ability": 1155, "code": 3, "tags": [13], "queue": False}
        pool = {**reject, "code": 1}
        rows = [
            [{**drone, "symbol": "drone"}, {**reject, "symbol": "spawning-pool"}],
            [{**pool, "symbol": "spawning-pool"}],
            [],
        ]
        self.study = {
            "seed": 3,
            "end_tick": 8,
            "result": "Victory",
            "binary_sha256": "a" * 64,
            "map_sha256": "b" * 64,
            "study": {
                "start": 4,
                "frames": [
                    {
                        "tick": i * 4,
                        "digest": "abc",
                        "neutral_tags": "def",
                        "commands": [
                            {**order, "source": 1, "point": [1, 2]} for order in orders
                        ],
                    }
                    for i, orders in enumerate([[drone, reject], [pool], []])
                ],
            },
            "book_trace": [
                {
                    "id": opening,
                    "world": {
                        "frame": i * 4,
                        "minerals": 200,
                        "gas": 0,
                        "supply_cap": 14,
                        "supply_used": 12,
                    },
                    "front": {
                        "active_id": opening,
                        "branch_reason": None,
                        "handoff": i == 2,
                        "steps": [0] if i < 2 else [],
                    },
                    "readiness": [[True, True] for _ in book["steps"]],
                    "orders": orders,
                }
                for i, orders in enumerate(rows)
            ],
        }
        self.control = copy.deepcopy(self.study)
        del self.control["book_trace"]

    def test_gameplay_identity_permits_neutral_tag_digest_churn(self):
        self.control["study"]["frames"][0]["neutral_tags"] = "changed"
        self.control["replay_path"] = "other.SC2Replay"
        result = review(self.study, self.control)
        self.assertTrue(result["comparison"]["identical"])
        self.assertEqual(result["comparison"]["neutral_digest_changes"], 1)
        self.assertEqual(result["comparison"]["matched_frame_count"], 3)
        self.assertEqual(result["departures"]["additional-worker"]["count"], 1)
        self.assertEqual(result["first_rejection"]["tick"], 0)
        self.assertEqual(result["steps"][0]["loops_from_affordable"], 4)
        self.assertEqual(result["handoff"]["tick"], 8)

    def test_production_point_change_and_seed_mismatch_fail_parity(self):
        self.control["study"]["frames"][1]["commands"][0]["point"] = [2, 2]
        self.control["seed"] = 4
        result = review(self.study, self.control)["comparison"]
        self.assertFalse(result["identical"])
        self.assertEqual(result["report_differences"], ["seed"])
        self.assertEqual(
            result["first_frame_difference"], {"tick": 4, "fields": ["commands"]}
        )

    def test_single_study_distinguishes_extra_purchase_from_unattempted_frontier(self):
        self.study["book_trace"][-1]["front"].update(handoff=False, steps=[1])
        result = review(self.study)
        self.assertIsNone(result["comparison"])
        self.assertEqual(result["departures"]["additional-worker"]["count"], 1)
        self.assertEqual(
            result["unresolved_frontier_without_matching_purchase"],
            [{"index": 1, "symbol": "overlord", "ready_tick": 8, "affordable_tick": 8}],
        )

    def test_malformed_production_trace_and_truncated_control_fail(self):
        self.study["book_trace"][0]["orders"][0]["ability"] = 1
        with self.assertRaisesRegex(ValueError, "production differs"):
            review(self.study)
        self.study["book_trace"][0]["orders"][0]["ability"] = 1342
        self.control["study"]["frames"].pop()
        with self.assertRaisesRegex(ValueError, "complete native study"):
            review(self.study, self.control)
