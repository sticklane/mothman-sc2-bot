import csv
import tempfile
import unittest
from pathlib import Path

from choice_contacts import COMMAND, arc, consequences, decode, evidence
from choice_report import ability_rows, matched_report, matched_windows
from drill_choices import (
    action_comparison,
    availability,
    compatible,
    decision_loop,
    later_samples,
    review,
    roster_tags,
)
from upgrade_pairs import compare_pair, pairs


class ChoiceTests(unittest.TestCase):
    def setUp(self):
        self.ours = {1: ("marine", 0, 0), 2: ("marine", 1, 0), 3: ("scv", 2, 0)}
        self.foes = {4: ("zealot", 6, 0)}
        self.events = [
            (1, 1, [1, 2], "target", 4, None),
            (2, 2, [4], "move", None, (12, 0)),
            (3, 1, [1], "move", None, (5, 0)),
            (4, 1, [1], "attack", None, (6, 0)),
            (5, 1, [3], "mineral", 7, None),
            (6, 1, [3], "move", None, (-4, 2)),
            (7, 1, [2], "hold", None, None),
        ]
        self.d = {
            "side": 1,
            "match": "TvP",
            "role": "field",
            "parallel": True,
            "window": 90,
            "source": "excluded",
            "own": {"marine": 2, "scv": 1},
            "enemy": {"zealot": 1},
            "own_ids": [15],
            "enemy_ids": [],
            "own_upgrades": ["Stim"],
            "enemy_upgrades": [],
            "noncombat": False,
            "evidence": evidence(self.ours, self.foes, self.events, 1),
        }
        self.scene = {
            "t": 10,
            "xy": [1, 2],
            "side": 1,
            "own": self.d["own"],
            "enemy": self.d["enemy"],
            "upgrades": ["Stimpack"],
            "opposing": [],
            "parallel": 2,
            "patch": "old",
            "year": 2024,
            "evidence": {"actions": [], "arc": None, "selected": 1, "gap": 5},
            "after": {"products": [], "deaths": [0, 1]},
        }

    def test_blink_replay_links(self):
        tracker = [
            {"_event": "SPlayerSetupEvent", "m_userId": i, "m_playerId": i + 1}
            for i in range(2)
        ]
        for build, link in [(75689, 218), (92440, 220), (93333, 220)]:
            events = [
                {
                    "_event": COMMAND,
                    "_userid": {"m_userId": 0},
                    "_gameloop": 10,
                    "m_abil": {"m_abilLink": code, "m_abilCmdIndex": index},
                    "m_data": {"TargetPoint": {"x": 4096, "y": 8192}} if point else {},
                }
                for code, index, point in [
                    (link, 0, True), (link, 1, True), (link, 0, False), (689, 0, True)
                ]
            ]
            orders = decode(tracker, events, build)
            self.assertEqual([o[3] for o in orders], ["blink", "other", "other", "other"])
            self.assertIsNone(decode(tracker, events, 123))

    def test_blink_selection_and_return_fire(self):
        team = {1: ("stalker", 0, 0), 2: ("stalker", 1, 0), 3: ("zealot", 2, 0)}
        events = [
            (5, 1, [1], "blink", None, (-4, 0)),
            (5, 1, [2], "attack", None, (4, 0)),
            (6, 1, [3], "attack", None, (4, 0)),
            (6, 1, [2], "target", 99, None),
            (7, 2, [4], "blink", None, (10, 0)),
            (8, 1, [3], "blink", None, (10, 0)),
        ]

        def read(extra):
            return evidence(team, self.foes, events + extra, 1)

        self.assertEqual(read([])["actions"], ["attack_order", "single_blink_order"])
        result = read([(9, 1, [2], "target", 4, None), (12, 1, [1, 2], "blink", None, (-5, 0))])
        self.assertIn("attack_after_blink", result["actions"])
        self.assertIn("group_blink_order", result["actions"])
        self.assertEqual([o["local"] for o in result["blink_orders"]], [1, 2])
        mixed = evidence(team, self.foes, [(1, 1, [1, 9], "blink", None, (5, 0))], 1)
        self.assertEqual(mixed["actions"], [])
        self.assertEqual(mixed["blink_orders"], [{"tick": 1, "local": 1, "selected": 2}])
        drill = dict(self.d, evidence=result)
        self.assertNotIn("single_blink_order", action_comparison(drill, [self.scene]))
        peer = dict(self.scene, evidence=mixed)
        self.assertIn("single_blink_order", action_comparison(drill, [peer]))

    def test_actors_and_targets(self):
        self.assertEqual(
            set(self.d["evidence"]["actions"]),
            {
                "approach_order",
                "attack_order",
                "pursuit_order",
                "focus_order",
                "attack_move_attack",
                "hold_link",
                "withdraw_order",
                "mineral_redirect",
            },
        )
        self.assertIsNone(evidence(self.ours, self.foes, None, 1))
        events = [(1, 1, [8], "hold", None, None), (2, 1, [1, 2], "target", 9, None)]
        self.assertEqual(evidence(self.ours, self.foes, events, 1)["selected"], 0)
        self.assertIsNone(arc([(1, 0)], [(0, 1)]))
        self.assertEqual(arc([(1, 0), (0, 1), (-1, 0)], [(0, 0)]), 180)

    def test_no_pooled_attack_cycle_or_focus_from_one_actor(self):
        events = [
            (1, 1, [1], "target", 4, None),
            (2, 1, [2], "move", None, (5, 0)),
            (3, 1, [1], "target", 4, None),
        ]
        self.assertEqual(
            evidence(self.ours, self.foes, events, 1)["actions"],
            ["approach_order", "attack_order"],
        )

    def test_attack_scope_counts_commands_and_keeps_outside_targets_separate(self):
        events = [
            (1, 1, [1, 2], "target", 4, None),
            (2, 1, [1, 9], "attack", None, (30, 0)),
            (3, 1, [2, 9], "target", 4, None),
            (4, 1, [9], "attack", None, (0, 0)),
            (5, 2, [4], "target", 1, None),
            (6, 1, [1, 2], "target", 8, None),
        ]
        result = evidence(self.ours, self.foes, events, 1)
        self.assertEqual(result["attack_scope"], {"local": 1, "shared": 2, "outside_target": 1})
        outside = evidence(self.ours, self.foes, events[-1:], 1)
        self.assertNotIn("attack_order", outside["actions"])
        self.assertEqual(outside["selected"], 0)

    def test_loss_credit_uses_the_starting_rosters(self):
        effects = [
            (2, "kill", 1, 4, 1, 0, 0, None),
            (3, "kill", 1, 7, 2, 0, 0, None),
            (4, "kill", 1, None, 3, 0, 0, None),
            (5, "kill", 2, 8, 4, 0, 0, None),
            (6, "kill", 2, 1, 9, 0, 0, None),
        ]
        out = consequences(effects, 0, 2, self.ours, self.foes)
        self.assertEqual(out["deaths"], [3, 1])
        self.assertEqual(out["by_roster"], [1, 0])
        self.assertEqual(out["by_other"], [1, 1])
        self.assertEqual(out["by_unknown"], [1, 0])

    def test_follow_tags_and_ignore_other_front(self):
        effects = [
            (4, "kill", 1, 1, 7, 1, 1, None),
            (5, "kill", 1, 1, 4, 80, 80, None),
            (6, "product", 1, 2, 6, 2, 2, "ForceField"),
            (90, "kill", 2, 4, 1, 0, 0, None),
        ]
        self.assertEqual(
            consequences(effects, 0, 1, self.ours, self.foes),
            {"deaths": [0, 1], "products": [1526], "by_roster": [0, 1],
             "by_other": [0, 0], "by_unknown": [0, 0]},
        )
        pts = {
            100: {1: (1, "marine", 0, 0), 4: (2, "zealot", 6, 0), 8: (1, "scv", 0, 1)}
        }
        (row,) = later_samples(
            self.d, pts, self.events, effects, (self.ours, self.foes), 0, 190
        )
        self.assertEqual(row["own"], {"marine": 1})
        self.assertFalse(
            list(
                later_samples(
                    self.d, pts, self.events, effects, (self.ours, self.foes), 0, 189
                )
            )
        )

    def test_tech_both_sides(self):
        self.assertTrue(compatible(self.d, self.scene))
        self.assertFalse(compatible(self.d, dict(self.scene, opposing=["Charge"])))
        self.assertFalse(compatible(dict(self.d, enemy_ids=None), self.scene))
        self.assertFalse(
            compatible(dict(self.d, own_ids=[], own_upgrades=[]), self.scene)
        )
        self.assertTrue(
            compatible(
                dict(self.d, enemy_ids=[86]), dict(self.scene, opposing=["Charge"])
            )
        )

    def test_patch_and_game_support(self):
        scenes = [
            dict(self.scene, key=k) for k in ["excluded", "a", "a", "b", "c", "d", "e"]
        ]
        scenes.extend(
            [
                dict(self.scene, key="f", parallel=1),
                dict(self.scene, key="g", patch="new"),
                dict(
                    self.scene, key="h", evidence=dict(self.scene["evidence"], gap=18)
                ),
            ]
        )
        idx = {("TvP", "field"): scenes}
        new, old = review(self.d, idx)["peers"]
        self.assertEqual(
            (new["games"], old["games"], old["same_concurrency"], old["aligned"]),
            (1, 7, 6, 5),
        )
        self.assertTrue(old["review"])
        self.assertFalse(new["review"])
        unknown = review(dict(self.d, evidence=None), idx)
        self.assertFalse(unknown["comparable"])
        self.assertFalse(any(p["review"] for p in unknown["peers"]))

    def test_matched_exchanges_weight_windows_and_filter_partial_evidence(self):
        local = dict(
            self.d,
            start_verified=True,
            after=self.scene["after"],
            key="local",
            name="test",
            front=1,
            tick=100,
            active_fronts=2,
            outcome="loss",
        )
        a = dict(
            self.scene,
            key="a",
            evidence=dict(self.scene["evidence"], actions=["attack_order"]),
        )
        b = dict(self.scene, key="b")
        far = dict(self.scene, key="far", evidence=dict(self.scene["evidence"], gap=40))

        def sample(*scenes):
            return dict(local, **review(local, {("TvP", "field"): scenes}))

        first = sample(a, b, far)
        other = dict(sample(b), tick=200, phase="later", unlocated=[{}, {}])
        for missing in [None, [None, None], [{"marine": 1}, {}]]:
            self.assertFalse(list(matched_windows([dict(other, unlocated=missing)])))
        with tempfile.TemporaryDirectory() as folder:
            lines = matched_report(
                Path(folder), [first, other, dict(first, start_verified=False)]
            )
            self.assertIn("| old | 2 | 2 | attack_order | 100.0% | 25.0% |", lines)
            with (Path(folder) / "exchanges.csv").open() as stream:
                records = list(csv.DictReader(stream))
        self.assertEqual([float(r["weight"]) for r in records], [0.5, 0.5, 1.0])
        self.assertEqual([r["game"] for r in records], ["a", "b", "b"])
        self.assertEqual(records[0]["our_attack_local"], "2")
        self.assertEqual(records[0]["our_attack_shared"], "0")
        self.assertEqual(records[0]["pro_attack_shared"], "")

    def test_report_separates_outside_support_and_eligible_blink_windows(self):
        after = {"deaths": [0, 1], "by_roster": [0, 0], "by_other": [0, 1],
                 "by_unknown": [0, 0], "products": []}
        signals = {"actions": [], "selected": 1, "arc": 30, "blink_orders": []}
        peer = dict(self.scene, game="pro", tick=10, aligned=True, after=after, decisions=signals)
        local = dict(
            self.d, key="local", name="sample", start_verified=True, active_fronts=1,
            front=1, tick=123, outcome="loss", after=after, comparable=True, own={"stalker": 2},
            own_ids=[87], evidence=dict(signals, actions=["single_blink_order"]),
            peers=[{"patch": "patch", "examples": [peer]}],
        )
        with tempfile.TemporaryDirectory() as folder:
            lines = matched_report(Path(folder), [local, dict(local, own_ids=[])])
            self.assertIn("| patch | 1 | 1 | single_blink_order | 100.0% | 0.0% |", lines)
            with (Path(folder) / "exchanges.csv").open() as stream:
                row = next(csv.DictReader(stream))
        self.assertEqual(row["pro_enemy_losses_by_other"], "1")
        self.assertEqual(row["enemy_losses_by_roster"], "0")

    def test_offer_order_and_receipt_stay_separate(self):
        row = {
            "key": "clip",
            "name": "test",
            "front": None,
            "outcome": "win",
            "expected": {"ids": [1442, 3687], "accepted": {"3687": 1}},
        }
        old = list(ability_rows([row]))
        self.assertIsNone(old[1]["offered_samples"])
        self.assertIsNone(old[1]["orders"])
        self.assertEqual(old[1]["script_accepted"], 1)
        row["availability"] = {
            "actor_samples": 2,
            "missing": 1,
            "offers": {"1442": [100, 2]},
            "receipts": {"3687": {"1": 1, "unknown": 1}, "23": {"83": 1}},
        }
        attack, specific, generic = ability_rows([row])
        self.assertFalse(attack["expected"])
        self.assertEqual((attack["orders"], attack["accepted"]), (1, 0))
        self.assertEqual((specific["offered_samples"], specific["orders"]), (2, 0))
        self.assertEqual(
            (
                generic["offered_samples"],
                generic["orders"],
                generic["accepted"],
                generic["unknown_response"],
            ),
            (0, 2, 1, 1),
        )

    def test_delayed_observation_cannot_label_an_earlier_order(self):
        snap = {
            "loop": 14,
            "p2_source": "owner",
            "p1": [{"type": "SCV"}],
            "p2": [{"type": "Zealot"}],
        }
        row = {
            "start_loop": 10,
            "fight_snapshots": {"start": snap},
            "p1_start_types": {"scv": 1},
            "p2_start_types": {"zealot": 1},
        }
        self.assertEqual(decision_loop(row, 0), 14)
        snap["p2_source"] = "stale"
        self.assertEqual(decision_loop(row, 0), 10)
        snap["p2_source"] = "owner"
        snap["p2"] = []
        self.assertEqual(decision_loop(row, 0), 10)

    def test_recover_worker_identity_without_reusing_spawn_coordinates(self):
        units = {
            1: [1, 1, "SCV", 100, 100, None, []],
            2: [1, 19, "SCV", 10, 10, None, []],
            3: [2, 10, "Zealot", 10, 10, None, []],
        }
        self.assertEqual(roster_tags({"units": units}, 10, 1, {"scv": 1}), {1})
        self.assertFalse(roster_tags({"units": units}, 20, 1, {"scv": 1}))
        pts = {100: {2: (1, "scv", 7, 0), 3: (2, "zealot", 6, 0)}}
        (later,) = later_samples(
            dict(self.d, evidence=None),
            pts,
            self.events,
            [],
            ({1, 2}, {3}),
            20,
            190,
            units,
        )
        self.assertEqual(later["unlocated"], [{"scv": 1}, {}])
        self.assertEqual(later["evidence"]["gap"], 1)

    def test_single_tech_pair_preserves_other_side(self):
        r = {
            "id": "mixed",
            "p1_units": [["zealot", 1]],
            "p2_units": [["marine", 2]],
            "p1_upgrades": ["Charge", "Blink"],
            "p2_upgrades": ["Stim"],
            "expected_abilities": [5],
        }
        a, b = pairs([r])
        self.assertEqual(a[0]["uid"], 86)
        self.assertEqual(a[1]["p1_upgrades"], ["Blink"])
        self.assertEqual(a[1]["p2_upgrades"], ["Stim"])
        self.assertEqual(b[1]["p1_upgrades"], ["Charge", "Blink"])
        self.assertEqual(b[1]["p2_upgrades"], [])
        self.assertNotIn("expected_abilities", a[2])
        self.assertEqual(r["expected_abilities"], [5])

    def test_orders_after_resolution_do_not_count(self):
        row = {
            "start_loop": 10,
            "end_loop": 50,
            "p1_ability_windows": [
                {"loop": 22, "groups": [{"actors": [[3]], "available": [11]}]}
            ],
            "p1_command_log": [[25, 11, 1, [3], None, False]],
        }
        result = availability(row, {"starting_tags": [[3]], "end_loop": 13})
        self.assertTrue(result["offers"])
        self.assertFalse(result["receipts"])

    def test_wrong_upgrade_and_clock_drift_are_separate(self):
        arm = {
            "duel_seed": 1,
            "p1_start_xy": [0, 2],
            "arena_cx": 2,
            "arena_cy": 3,
            "p1_start_types": {"zealot": 2},
            "p2_start_types": {"roach": 1},
            "applied_p1_upgrade_ids": [],
            "applied_p2_upgrade_ids": [],
            "winner": "Draw",
            "start_loop": 10,
            "end_reason": "max_loops",
        }
        pair = {"uid": 86, "side": "p1"}
        result = compare_pair(
            pair, arm, dict(arm, applied_p1_upgrade_ids=[86], start_loop=12)
        )
        self.assertFalse(result["mismatch"])
        self.assertFalse(result["same_start_loop"])
        self.assertIsNone(result["same_first_snapshot"])
        self.assertEqual(
            compare_pair(pair, arm, arm)["mismatch"], ["applied_p1_upgrade_ids"]
        )

    def test_readiness_and_receipts(self):
        row = {
            "start_loop": 10,
            "end_loop": 24,
            "p1_ability_windows": [
                {
                    "loop": 10,
                    "groups": [
                        {"available": [1, 11], "actors": [[3], [5]]},
                        {"available": None, "actors": [[4]]},
                    ],
                }
            ],
            "p1_command_log": [
                [12, 11, 88, [3], None, False],
                [13, 11, 1, [5], None, False],
            ],
        }
        self.assertIsNone(availability(row, {"starting_tags": []}))
        self.assertIsNone(availability({}))
        result = availability(row, {"starting_tags": [[3, 4]]})
        self.assertEqual(result["offers"]["11"], [10, 1])
        self.assertEqual(result["missing"], 1)
        self.assertEqual(result["receipts"], {"11": {"88": 1}})
        self.assertIsNone(result["enemy_targets"])
        row["p1_target_views"] = [
            {"command": i, "alliance": 4, "display": 1, "tile": 1, "on_screen": True}
            for i in (0, 1)
        ]
        (first,) = availability(row, {"starting_tags": [[3]]})["enemy_targets"]
        self.assertEqual(
            (first["tile"], first["response"], first["orders"]), (1, 88, 1)
        )
