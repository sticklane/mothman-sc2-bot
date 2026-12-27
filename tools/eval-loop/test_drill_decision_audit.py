from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from drill_decision_audit import (
    Order,
    controller_evidence,
    discover,
    front_orders,
    get_replays,
    qualify,
    tactical_order,
)


def attempt():
    side = {
        "roster": {"marine": 2}, "roster_source": "arena_front_tags",
        "full": {"tactical_orders": 3},
    }
    return {
        "audit_status": "audited", "validity": "finished", "scoring_mode": "combat",
        "controllers": {"accepted_commands": [5, 6], "live_pair_verified": True},
        "fronts": [
            {"front": index, "start": 16, "end": 96,
             "sides": [dict(side, side=1), dict(side, side=2)]}
            for index in (1, 2)
        ],
    }


class Qualification(unittest.TestCase):
    def test_complete_two_front_combat_qualifies(self):
        row = attempt()
        result = qualify(row)
        self.assertEqual(result["status"], "qualified")
        self.assertEqual(result["qualified_fronts"], 2)
        self.assertTrue(all(front["training"]["eligible"] for front in row["fronts"]))

    def test_unverified_pressure_on_second_base_excludes_otherwise_active_game(self):
        result = qualify(dict(attempt(), two_base_valid=False))
        self.assertFalse(result["eligible"])
        self.assertIn("two_base_pressure_unverified", result["reasons"])

    def test_missing_local_order_on_one_front_excludes_whole_run(self):
        row = attempt()
        row["fronts"][1]["sides"][1]["full"] = {"tactical_orders": 0}
        result = qualify(row)
        self.assertFalse(result["eligible"])
        self.assertEqual(result["fronts_failing_gate"], [2])
        self.assertEqual(result["qualified_fronts"], 1)
        reasons = row["fronts"][1]["training"]["sides"][1]["reasons"]
        self.assertEqual(reasons, ["no_local_tactical_orders"])

    def test_missing_live_receipt_or_stalemate_excludes_active_replay(self):
        row = attempt()
        row["controllers"] = {"accepted_commands": [0, None], "live_pair_verified": False}
        row["validity"] = "no_damage_stalemate"
        receipt = qualify(row)
        self.assertFalse(receipt["eligible"])
        self.assertCountEqual(receipt["reasons"], [
            "no_damage_stalemate", "unverified_live_controllers",
            "p1_no_accepted_commands", "p2_missing_accept_receipt",
        ])

    def test_inactive_or_unverified_front_excludes(self):
        row = attempt()
        row["fronts"][0]["end"] = 16
        row["fronts"][1]["sides"][0]["roster_source"] = "unverified_roster"
        result = qualify(row)
        self.assertEqual(result["fronts_failing_gate"], [1, 2])
        self.assertEqual(row["fronts"][0]["training"]["status"], "inactive")

    def test_noncombat_is_diagnostic_even_with_both_live_controllers(self):
        row = attempt()
        row["scoring_mode"] = "non-combat"
        result = qualify(row)
        self.assertEqual(result["status"], "noncombat")
        self.assertFalse(result["eligible"])
        self.assertNotIn("training", row["fronts"][0])

    def test_accepted_receipts_are_measured_independently_of_replay_counts(self):
        report = {
            "opponent_mode": "self", "challenger": "Mothman-T", "p1_bot": "Mothman-T", "p2_bot": "Mothman-P",
            "rival_sha256": "rival-build-proof", "p1_ability_accepted": {"23": 2, "16": 3},
            "rival_accepted": 4,
        }
        evidence = controller_evidence(report)
        self.assertEqual(evidence, {"accepted_commands": [5, 4], "live_pair_verified": True})
        self.assertFalse(controller_evidence(report | {"rival_sha256": ""})["live_pair_verified"])


class TacticalOrders(unittest.TestCase):
    def test_economic_builder_and_cross_front_orders_do_not_qualify(self):
        workers = {1: ("scv", 8, 8)}
        build = Order(10, 1, (1,), "other", None, (8, 8), (8, 8), "Build Supply Depot", False)
        gather = Order(12, 1, (1,), "mineral", 3, None, (9, 8), "Gather mineral", False)
        move = Order(16, 1, (1,), "move", None, (8, 8), (8, 8), "Move", False)
        for order in (build, gather, move):
            with self.subTest(order=order.ability):
                self.assertFalse(tactical_order(order, workers, 0, 0, False))
        self.assertTrue(tactical_order(move, workers, 0, 0, True))
        self.assertFalse(tactical_order(move, workers, 1, 0, True))

    def test_front_counts_keep_economic_orders_without_crediting_them(self):
        actors = {1: ("marine", 8, 8), 2: ("scv", 8, 9)}
        move = Order(12, 1, (1,), "move", None, (8, 8), (8, 8), "Move", False)
        gather = Order(16, 1, (2,), "mineral", 3, None, (9, 8), "Gather mineral", False)
        outside = Order(20, 1, (1,), "move", None, (40, 40), (40, 40), "Move", False)
        events = [move, gather, outside]
        result = front_orders(events, actors, {move: 0, gather: None, outside: 1}, 0, 8, False)
        self.assertEqual(result["commands"], 3)
        self.assertEqual(result["tactical_orders"], 1)
        self.assertEqual(result["scope"]["outside_front_destination"], 1)

    def test_ambiguous_cross_front_selection_does_not_qualify(self):
        actors = {1: ("marine", 8, 8)}
        move = Order(16, 1, (1, 2), "move", None, (15, 12), (15, 12), "Move", False)
        self.assertFalse(tactical_order(move, actors, None, 0, False))
        self.assertTrue(tactical_order(move, actors, 0, 0, False))


class Artifacts(unittest.TestCase):
    def test_discover_current_and_future_groups(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            groups = ["core", "extra", "drone", "retry", "repair", "rematch", "future"]
            for name in groups:
                attempt_dir = root / name / "a"
                attempt_dir.mkdir(parents=True)
                (attempt_dir / "status.json").touch()
            self.assertCountEqual([path.parent.parent.name for path in discover(root, None)], groups)
            self.assertEqual([path.parent.parent.name for path in discover(root, ["repair"])], ["repair"])

    def test_relocated_run_prefers_colocated_recording(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            original = root / "original" / "fight.SC2Replay"
            copied = root / "copy" / "replays" / original.name
            for replay in (original, copied):
                replay.parent.mkdir(parents=True)
                replay.touch()
            self.assertEqual(get_replays(copied.parent.parent, {"replay": str(original)}), [copied])


if __name__ == "__main__":
    unittest.main()
