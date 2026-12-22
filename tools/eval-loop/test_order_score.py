"""Matched opening interventions, using the arena v1 owner sample format."""

import unittest
from copy import deepcopy

from order_score import compare


def sample(arm):
    def unit(tag, kind, value, x):
        return {
            "tag": tag,
            "type": kind,
            "hp": 40,
            "shield": 10,
            "energy": 0,
            "flying": False,
            "value": value,
            "x": x,
            "y": 88,
        }

    start = {
        "loop": 20,
        "p2_loop": 20,
        "p2_source": "owner",
        "p1": [unit(11, "marine", 50, 75), unit(12, "marine", 50, 75)],
        "p2": [unit(21, "zealot", 100, 84), unit(22, "zealot", 100, 84)],
    }
    end = deepcopy(start)
    end.update(loop=200, p2_loop=200)
    attacking = arm == "attack"
    trial = {
        "arm": arm,
        "start_sha256": "a" * 64,
        "cohort": [11, 12],
        "accepted": True,
        "observed": [12, 11],
        "advance": 2.5 if attacking else -3.5,
        "ability": 23 if attacking else 16,
        "target": [84 if attacking else 63, 88],
        "offset": 0,
    }
    return {
        "id": "opening",
        "category": "kiting-concave",
        "terrain": "open",
        "effective_map": "AcropolisAIE.SC2Map",
        "race": "Terran",
        "enemy_race": "Protoss",
        "opponent_mode": "dummy",
        "scoring_mode": "combat",
        "allow_macro": False,
        "winner": "Mothman",
        "win_type": "points",
        "end_reason": "max_loops",
        "scenario_sha256": "1" * 64,
        "duel_seed": 23,
        "p1_start_xy": [33.5, 138.5],
        "start_loop": 20,
        "end_loop": 540,
        "p1_upgrades": ["Stim"],
        "p2_upgrades": [],
        "applied_p1_upgrade_ids": [15],
        "applied_p2_upgrade_ids": [],
        "p1_start_cnt": 2,
        "p2_start_cnt": 2,
        "p1_start_types": {"marine": 2},
        "p2_start_types": {"zealot": 2},
        "opening_trial": trial,
        "fight_snapshots": {
            "version": 1,
            "flags": [],
            "horizon_loops": 180,
            "start": start,
            "end": end,
        },
    }


class OrderScoreTest(unittest.TestCase):
    def setUp(self):
        self.a = sample("attack")
        self.b = sample("retreat")

    def test_death_trade_and_survivor_health_are_separate(self):
        end = self.a["fight_snapshots"]["end"]
        end["p2"].pop()
        end["p1"][0]["shield"] = 1
        self.b["fight_snapshots"]["end"]["p1"].pop()
        self.b.update(winner="MicroDummy")
        result = compare(self.a, self.b)
        self.assertAlmostEqual(result["trade_delta"], 0.5)
        self.assertTrue(result["executed_both"])
        self.assertEqual(result["attack"]["p1"]["survivor_damage"], 9)
        self.assertEqual(result["attack"]["winner"], "win")
        self.assertEqual(result["retreat"]["winner"], "loss")
        self.assertEqual(result["retreat"]["cohort_survivors"], 1)
        self.assertEqual(result["retreat"]["advance"], -3.5)

    def test_execute_requires_all_tags_and_acceptance(self):
        for accepted, tags in [(True, []), (True, [11]), (False, [11, 12])]:
            self.b["opening_trial"].update(
                accepted=accepted, observed=tags, advance=None
            )
            self.b["fight_snapshots"]["end"]["p1"][0]["shield"] = 9
            result = compare(self.a, self.b)
            self.assertFalse(result["executed_both"])
            self.assertTrue(result["attack"]["no_contact"])
            self.assertFalse(result["retreat"]["no_contact"])
            self.assertEqual(result["trade_delta"], 0)

    def test_early_ko_and_changed_roster_order(self):
        self.a.update(win_type="ko", end_reason="ko_eliminated", end_loop=100)
        self.a["fight_snapshots"]["end"].update(loop=100, p2_loop=100, p2=[])
        self.b["fight_snapshots"]["start"]["p1"].reverse()
        result = compare(self.a, self.b)
        self.assertEqual(result["attack"]["loops"], 80)
        self.assertAlmostEqual(result["trade_delta"], 2 / 3)
        self.a.update(win_type="points")
        with self.assertRaises(ValueError):
            compare(self.a, self.b)

    def test_unmatched_or_faulty_trials_are_not_scored(self):
        for key, value in (
            ("opening_trial", None),
            ("duel_seed", 0),
            ("duel_seed", 35),
            ("scenario_sha256", "b" * 64),
            ("p1_start_xy", None),
            ("p1_upgrades", ["Blink"]),
            ("applied_p1_upgrade_ids", []),
            ("applied_p1_upgrade_ids", [19]),
            ("p2_start_cnt", 1),
            ("p1_start_types", {"marine": 1}),
            ("allow_macro", True),
            ("end_reason", "crash"),
            ("winner", "unknown"),
            ("debug_errors", ["failed"]),
            ("timed_out", True),
            ("opponent_mode", "self"),
            ("error", "runner fault"),
        ):
            with self.subTest(field=key), self.assertRaises(ValueError):
                compare(self.a, dict(self.b, **{key: value}))
        for key, value in (
            ("start_sha256", "2" * 64),
            ("arm", "attack"),
            ("ability", 23),
            ("offset", 4),
            ("cohort", [11]),
            ("cohort", [11, 11]),
            ("observed", [21]),
            ("observed", [12, 12]),
            ("accepted", None),
            ("target", [84, 88]),
            ("target", [float("nan"), 0]),
            ("advance", float("inf")),
        ):
            row = deepcopy(self.b)
            row["opening_trial"][key] = value
            with self.subTest(field=key), self.assertRaises(ValueError):
                compare(self.a, row)

    def test_owner_and_roster_validation(self):
        for sample_key in ("start", "end"):
            for key, value in (("p2_source", "visible"), ("p2_loop", 27), ("loop", 17)):
                row = deepcopy(self.b)
                row["fight_snapshots"][sample_key][key] = value
                with self.subTest(key=key), self.assertRaises(ValueError):
                    compare(self.a, row)
            for key, value in (
                ("tag", 11),
                ("tag", 95),
                ("value", 0),
                ("value", float("nan")),
                ("type", "ghost"),
            ):
                row = deepcopy(self.b)
                row["fight_snapshots"][sample_key]["p1"][1][key] = value
                with self.subTest(key=key), self.assertRaises(ValueError):
                    compare(self.a, row)
        for key, value in (
            ("version", 2),
            ("start", None),
            ("end", None),
            ("flags", ["incomplete_start"]),
            ("flags", ["cargo"]),
        ):
            row = deepcopy(self.b)
            row["fight_snapshots"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                compare(self.a, row)

    def test_owner_retry_matches_sampling_and_pre_action_state(self):
        for row in (self.a, self.b):
            snap = row["fight_snapshots"]
            snap["start"].update(loop=24, p2_loop=24)
            snap["end"].update(loop=204, p2_loop=204)
        self.b["fight_snapshots"]["start"]["p1"][0]["x"] = 74
        self.assertTrue(compare(self.a, self.b)["executed_both"])
        self.b["fight_snapshots"]["start"]["p2_loop"] = 20
        with self.assertRaises(ValueError):
            compare(self.a, self.b)

    def test_first_step_requires_both_decision_clocks(self):
        for row in (self.a, self.b):
            row["opening_trial"].update(
                offset=4, step=4, decision_loop=24, owner_loop=24
            )
        self.assertTrue(compare(self.a, self.b)["executed_both"])
        self.b["opening_trial"]["owner_loop"] = 20
        with self.assertRaises(ValueError):
            compare(self.a, self.b)

    def test_translated_delivery_does_not_replace_direct_order_evidence(self):
        self.b["opening_trial"].update(observed=[11], translated=[12])
        result = compare(self.a, self.b)
        self.assertTrue(result["retreat"]["active_group"])
        self.assertFalse(result["executed_both"])
        self.b["opening_trial"].update(queued=[11])
        with self.assertRaises(ValueError):
            compare(self.a, self.b)

    def test_no_overrides_or_unverified_delayed_orders_even_when_both_match(self):
        for row in (self.a, self.b):
            row["opening_trial"]["offset"] = 4
        with self.assertRaises(ValueError):
            compare(self.a, self.b)
        for row in (self.a, self.b):
            row["opening_trial"]["offset"] = 0
            row["fight_snapshots"]["flags"] = ["energy_override"]
        with self.assertRaises(ValueError):
            compare(self.a, self.b)

    def test_same_loop_coordinates_are_checked(self):
        self.b["fight_snapshots"]["start"]["p1"][0]["x"] += 1
        with self.assertRaises(ValueError):
            compare(self.a, self.b)
