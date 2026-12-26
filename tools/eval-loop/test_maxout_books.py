import unittest
from unittest.mock import patch

from maxout_books import RACE_KEYS, compare


def receipt(tick, ability, result=1):
    return {"tick": tick, "ability": ability, "result": result}


def opening_host(race, samples, purchases, **flags):
    return {
        "race": race,
        "checkpoints": [{"tick": tick, "used": used} for tick, used in samples],
        "purchases": purchases,
        **flags,
    }


class MaxoutBooksTest(unittest.TestCase):
    def test_selects_the_nine_resolved_macro_references(self):
        references = set()
        total = 0
        for own in RACE_KEYS:
            for opponent in RACE_KEYS:
                result = compare(
                    {"race": own, "checkpoints": [], "purchases": []}, opponent
                )
                references.add(result["reference_book"])
                total += result["total_steps"]
                self.assertEqual(result["matched_steps"], 0)
                self.assertIsNone(result["first_unmatched_reached_step"])
        self.assertEqual(len(references), 9)
        self.assertEqual(total, 169)

    def test_matches_ordered_successes_and_reports_reached_gap(self):
        host = {
            "race": "Terran",
            "checkpoints": [
                {"tick": 0, "used": 12},
                {"tick": 8, "used": 14},
                {"tick": 12, "used": 16},
            ],
            "purchases": [
                receipt(12, 321, 3),  # Rejected Barracks.
                receipt(4, 321),  # Barracks before the Depot cannot fill step 1.
                receipt(8, 319),  # Depot.
                receipt(12, 320),  # Refinery.
            ],
        }
        result = compare(host, "Zerg")
        self.assertEqual(result["reference_book"], "TvZ-REAPER-FE-111-BIO-TANK")
        self.assertEqual(result["matched_steps"], 2)
        self.assertEqual(
            [(r["target"], r["accepted_tick"]) for r in result["steps"][:3]],
            [("supply-depot", 8), ("barracks", None), ("refinery", 12)],
        )
        gap = result["first_unmatched_reached_step"]
        self.assertEqual(
            (gap["target"], gap["observed_threshold_tick"]), ("barracks", 12)
        )
        self.assertEqual(
            (gap["status"], gap["first_accepted_tick"]), ("observed_elsewhere", 4)
        )
        depot = result["steps"][0]
        self.assertEqual(
            (depot["status"], depot["first_accepted_tick"]), ("matched", 8)
        )

    def test_rejected_orders_do_not_make_an_unmatched_target_observed(self):
        host = {
            "race": "Terran",
            "checkpoints": [{"tick": 4, "used": 14}],
            "purchases": [receipt(4, 319, 3)],
        }
        gap = compare(host, "Zerg")["first_unmatched_reached_step"]
        self.assertEqual((gap["target"], gap["status"]), ("supply-depot", "absent"))
        self.assertIsNone(gap["first_accepted_tick"])

    def test_does_not_reuse_a_receipt_for_a_repeated_target(self):
        result = compare(
            {
                "race": "Zerg",
                "checkpoints": [{"tick": 4, "used": 20}],
                "purchases": [receipt(4, 1344)],
            },
            "Terran",
        )
        overlords = [r for r in result["steps"] if r["target"] == "overlord"]
        self.assertGreater(len(overlords), 1)
        self.assertEqual([r["accepted_tick"] for r in overlords[:2]], [4, None])
        self.assertEqual(overlords[1]["status"], "observed_elsewhere")
        self.assertEqual(overlords[1]["first_accepted_tick"], 4)

    def test_skips_unknown_races_or_missing_catalog(self):
        self.assertIsNone(compare({"race": "Random"}, "Protoss"))
        self.assertIsNone(compare({"race": "Protoss"}, "Random"))
        with patch("maxout_books._references", return_value=({}, {})):
            self.assertIsNone(compare({"race": "Zerg"}, "Terran"))

    def test_gateway_reversion_is_not_construction_and_warp_in_is_training(self):
        host = opening_host(
            "Protoss",
            [(0, 12), (4, 14), (8, 16), (12, 17), (16, 17), (20, 25)],
            [
                receipt(4, 881),  # Pylon.
                receipt(8, 883),  # Gateway.
                receipt(12, 882),  # Assimilator.
                receipt(16, 1520),  # Warp Gate reverting to a Gateway.
                receipt(20, 1414),  # Warp-in Stalker.
            ],
        )
        result = compare(host, "Protoss")
        for view in (result, result["opening"]):
            gateways = [row for row in view["steps"] if row["target"] == "gateway"]
            self.assertEqual([row["accepted_tick"] for row in gateways], [8, None, None])
        stalker = next(row for row in result["opening"]["steps"] if row["target"] == "stalker")
        self.assertEqual(stalker["accepted_ability"], 1414)
        self.assertEqual(stalker["accepted_tick"], 20)
        self.assertEqual(len(stalker["orders"]), 1)

    def test_opening_counts_initial_assets_and_keeps_actual_order_supply(self):
        host = opening_host(
            "Zerg",
            [(0, 12), (4, 13), (8, 15), (12, 18), (16, 21), (20, 51)],
            [
                receipt(0, 1344, 3),
                receipt(4, 1344),
                receipt(8, 1152),
                receipt(12, 1155),
                receipt(16, 1344),
                receipt(20, 1152),
            ],
        )
        opening = compare(host, "Terran")["opening"]
        self.assertEqual(opening["cutoff_tick"], 20)
        self.assertEqual(opening["last_tick"], 16)
        rows = {(row["target"], row["reference_count"]): row for row in opening["steps"]}
        for key, tick, used, status in [
            (("overlord", 2), 4, 13, "on-trigger"),
            (("hatchery", 2), 8, 15, "early"),
            (("spawning-pool", 1), 12, 18, "late"),
            (("overlord", 3), 16, 21, "late"),
            (("hatchery", 3), None, None, "missing"),
        ]:
            with self.subTest(key=key):
                row = rows[key]
                self.assertEqual(
                    (row["accepted_tick"], row["used_at_order"], row["status"]),
                    (tick, used, status),
                )

    def test_opening_includes_supply_50_and_counts_paired_units(self):
        steps = [
            {
                "index": index,
                "kind": "train",
                "target_sym": "zergling",
                "target_count": count,
                "trigger": {"kind": "supply", "threshold": threshold},
                "tech": {"spawn_count": 2},
            }
            for index, (count, threshold) in enumerate([(2, 20), (4, 50), (6, 50), (8, 52)])
        ]
        host = opening_host(
            "Zerg",
            [(0, 12), (8, 20), (12, 50), (16, 50), (20, 51), (24, 49)],
            [receipt(tick, 1343) for tick in (8, 16, 20, 24)],
        )
        catalog = {"ZvT": {"id": "fixture", "matchup": "ZvT", "steps": steps}}
        with patch("maxout_books._references", return_value=(catalog, {1343: ("zergling", "train")})):
            opening = compare(host, "Terran")["opening"]
        self.assertEqual(opening["supply_limit"], 50)
        observed = opening["steps"]
        self.assertEqual([row["index"] for row in observed], [0, 1, 2])
        self.assertEqual([row["status"] for row in observed], ["on-trigger", "on-trigger", "missing"])
        self.assertEqual([r["ordinal"] for r in observed[1]["orders"]], [3, 4])
        self.assertEqual([r["accepted_tick"] for r in observed[1]["orders"]], [16, 16])

    def test_opening_censors_truncated_or_unsampled_orders(self):
        host = opening_host(
            "Terran", [(0, 12), (8, 14), (12, 50)], [receipt(6, 319), receipt(16, 321)]
        )
        opening = compare(host, "Zerg")["opening"]
        self.assertIsNone(opening["cutoff_tick"])
        self.assertEqual(opening["steps"][0]["accepted_tick"], 6)
        self.assertIsNone(opening["steps"][0]["used_at_order"])
        self.assertEqual(opening["steps"][0]["status"], "censored")
        self.assertEqual(opening["steps"][1]["status"], "censored")
        self.assertIsNone(opening["steps"][1]["accepted_tick"])

    def test_opening_frontier_distinguishes_receipts_from_ready_book_steps(self):
        def trace(tick, steps, readiness, choice="fallback"):
            return {
                "world": {"frame": tick},
                "front": {
                    "steps": steps,
                    "active_id": "TvZ-REAPER-FE-111-BIO-TANK",
                    "handoff": False,
                },
                "readiness": readiness,
                "choice": choice,
            }

        ready = [[True, True]] * 4
        unready_reaper = [*ready[:3], [True, False]]
        host = opening_host(
            "Terran",
            [(0, 12), (4, 14), (8, 16), (12, 18), (16, 50), (20, 51)],
            [receipt(4, 319)],
            book_trace=[
                trace(4, [1, 3], unready_reaper),
                trace(8, [1, 3], ready),
                trace(12, [3], ready, "save"),
                trace(16, [3], ready),
                trace(20, [3], ready),
            ],
        )
        opening = compare(host, "Zerg")["opening"]
        self.assertEqual(opening["steps"][0]["status"], "on-trigger")
        evidence = {row["index"]: row for row in opening["frontier"]}
        self.assertIsNone(evidence[0]["first_frontier_tick"])
        self.assertEqual(evidence[0]["ordinal_orders"], [{
            "ordinal": 1,
            "accepted_tick": 4,
            "frontier_head": 1,
            "ready_frontier": False,
            "choice": "fallback",
        }])
        self.assertEqual(evidence[1]["ready_head_fallback_frames"], 2)
        self.assertEqual(evidence[3]["trigger"], "milestone-ready")
        self.assertEqual(evidence[3]["first_frontier_tick"], 4)
        self.assertEqual(evidence[3]["first_ready_tick"], 8)
        self.assertEqual(evidence[3]["ready_head_fallback_frames"], 1)
        del host["book_trace"]
        self.assertNotIn("frontier", compare(host, "Zerg")["opening"])

    def test_nonstandard_openings_keep_legacy_overlay_without_opening_audit(self):
        for flags in (
            {"rush_goal": True}, {"rush": {"exit": "launched"}},
            {"twelve_pool": True}, {"auto_opening": True}, {"guard_expansion": True},
        ):
            with self.subTest(flags=flags):
                host = opening_host("Terran", [(0, 12), (8, 14)], [receipt(8, 319)], **flags)
                result = compare(host, "Zerg")
                self.assertIsNone(result["opening"])
                self.assertEqual(result["matched_steps"], 1)
