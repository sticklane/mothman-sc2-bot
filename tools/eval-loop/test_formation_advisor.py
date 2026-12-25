import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from choice_contacts import decode
from clips import ReplayCueError, protocol_path
from formation_advisor import (
    attack_move_result,
    command_window,
    compare_fronts,
    drill,
    leave_one_game_out,
    majority_result,
    order_timing,
    roster,
    withdrawal_report,
    without_history,
)
from test_volley_timing import point, select, tracking


class FormationTest(unittest.TestCase):
    def test_verified_builds_only_and_exact_first(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            compatible = root / "protocol95299.py"
            compatible.touch()
            for build in (94137, 95841):
                self.assertEqual(protocol_path(root, build), compatible)
                commands = decode(
                    tracking(1), [select(1), point(2, True), point(3)], build
                )
                self.assertEqual([r[3] for r in commands], ["attack", "move"])
            with self.assertRaises(ReplayCueError):
                protocol_path(root, 94138)
            exact = root / "protocol94137.py"
            exact.touch()
            self.assertEqual(protocol_path(root, 94137), exact)

    def setUp(self):
        self.fixture = {
            "tick": 240,
            "side": 2,
            "key": "proabc",
            "matchup": "TvZ",
            "units": [[1, 48, 0, 0], [2, 105, 3, 0]],
            "contact": {"anchor": 4},
        }
        self.sites = {1: [(0, (100, 0))], 2: [(0, (0, 0))]}
        self.front = {
            "guards": [7],
            "attackers": [6],
            "initial": [[48], [105]],
            "center": [30, 20],
            "samples": [[4, [[7, 31, 20]], [[6, 34, 20]]], [244, [[7, 61, 20]], []]],
            "orders": [[4, 23, [7], [34, 20], False], [5, 23, [7], 6, False]],
        }

    def sample(self):
        (item,) = drill(self.front, self.fixture, (5, 0), self.sites, True)
        return item[1]

    def test_first_command_matches_guards_and_preserves_unordered_units(self):
        def policy(orders):
            return {
                "fronts": [
                    {
                        "guards": [1, 2, 3, 4, 5, 6],
                        "orders": [[t, 23, tags, 7, False] for t, tags in orders],
                    }
                ]
            }

        trial = {
            "defend": policy([(4, [1, 2, 3]), (8, [4])]),
            "candidate": policy([(4, [2, 4, 5]), (12, [1, 2])]),
        }
        self.assertEqual(
            order_timing(trial, "candidate"),
            {
                "later": 1,
                "same": 1,
                "missing": 1,
                "earlier": 1,
                "new": 1,
                "neither": 1,
                "net_delay_loops": 4,
            },
        )

    def test_translate_before_comparing_and_keep_first_order(self):
        row = self.sample()
        self.assertEqual(
            row[2],
            ("TvZ", "marine", "unknown", None, True, "zergling", 1, 0, 1, "own base 1"),
        )
        self.assertEqual(row[3][0], 0.06)
        self.assertEqual(row[4:], ("attack", "middle center"))
        self.front["orders"] = self.front["orders"][1:]
        self.assertEqual(self.sample()[4], "target")

    def test_missing_is_not_an_order_or_a_death(self):
        self.front["orders"] = [[94, 23, [7], 6, False]]
        self.front["samples"][1][1] = []
        self.assertEqual(self.sample()[4:], (None, None))
        self.front["samples"][0][2] = []
        with self.assertRaisesRegex(ValueError, "partial"):
            self.sample()

    def test_reused_tag_must_match_source_side_and_geometry(self):
        tag = (4 << 18) + 2
        data = {
            "positions": [(240, tag, 1, 3), (240, 10, 4, 3)],
            "units": {
                tag: [2, 0, "Marine", 0, 0, None, []],
                10: [1, 0, "Zergling", 0, 0, None, []],
            },
        }
        self.assertEqual(roster(data, self.fixture), ((1, 3), {tag}))
        self.fixture["units"][1][-1] = 1
        with self.assertRaisesRegex(ValueError, "snapshot"):
            roster(data, self.fixture)

    def test_group_move_uses_fixed_enemy_position_and_confirmed_deaths(self):
        data = {
            "positions": [
                (240, 1, 4, 0),
                (240, 2, 6, 0),
                (240, 3, 3, 0),
                (480, 3, 10, 0),
            ],
            "units": {
                1: [2, 0, "Marine", 0, 0, None, []],
                2: [2, 0, "Marine", 0, 0, None, []],
                3: [1, 0, "Baneling", 0, 0, None, []],
            },
        }
        orders = [
            (245, 2, [1, 2, 9], "move", None, (10, 0)),
            (331, 2, [2], "target", 3, None),
        ]
        deaths = [
            {
                "_event": "NNet.Replay.Tracker.SUnitDiedEvent",
                "_gameloop": 310,
                "m_unitTagIndex": 0,
                "m_unitTagRecycle": 2,
            }
        ]
        result = command_window(self.fixture, data, orders, deaths, {1, 2}, 400)
        self.assertEqual(result["death_offsets"], {2: 70})
        self.assertEqual(result["observed_loops"], 160)
        (move,) = result["commands"]
        self.assertEqual((move["selected"], move["local"]), (3, [1, 2]))
        self.assertEqual(
            move["separation"]["Baneling"], {"before": {1: 1, 2: 3}, "destination": 7}
        )

    @patch("formation_advisor.net_trade", return_value=-100)
    def test_majority_ignores_outcome_and_ties_stay_on_control(self, _):
        delta = {"score": {}, "totals": {"guard_deaths": 2}}
        self.assertFalse(attack_move_result(["attack", "move"], delta)["picked"])
        self.assertTrue(
            attack_move_result(["attack", "attack", "target"], delta)["picked"]
        )
        with self.assertRaisesRegex(ValueError, "missing"):
            attack_move_result([], delta)

    @patch("formation_advisor.net_trade", return_value=-25)
    def test_move_vote_independent_of_outcomes_and_blink(self, _):
        delta = {"score": {}, "totals": {"guard_deaths": 1}}
        result = majority_result(["move", "move", "target"], delta, "move")
        self.assertTrue(result["picked"])
        self.assertEqual(result["alternative_trade"], -25)
        self.assertFalse(majority_result(["move", "blink"], delta, "move")["picked"])

    def test_random_trade_preserves_matchup_and_front_count(self):
        row = {
            "matchup": "PvZ",
            "fronts": 3,
            "picked": True,
            "key": "a",
            "alternative_trade": 100,
            "alternative_deaths": -2,
            "omission_delta": 2,
        }
        skip = {**row, "picked": False, "alternative_trade": -50}
        report = withdrawal_report(
            [row, skip, {**skip, "matchup": "TvZ"}, {**skip, "fronts": 1}]
        )
        self.assertEqual(report["expected_random_trade"], 25)
        self.assertEqual(report["majority_move"]["defenders_saved"], 2)
        self.assertEqual(report["skipped"]["trials"], 3)
        self.assertEqual(report["always"]["net_trade"], -50)
        self.assertEqual(report["extra_omitted_unit_orders"], 2)

    def test_comparison_keeps_missing_trials_and_matching_settings(self):
        row = {
            "fixture_hash": "a",
            "fronts": 1,
            "picked": True,
            "alternative_trade": 100,
            "alternative_deaths": -1,
            "settings": {"seed": 4},
        }

        def report(*rows):
            return {"weights": "frozen", "covered_withdrawal": {"trials": rows}}

        single = report(row, {**row, "fixture_hash": "b"})
        parallel = {**row, "fronts": 3, "alternative_trade": -50}
        pair = compare_fronts(single, report(parallel))
        self.assertEqual(pair["single_only"], ["b"])
        self.assertEqual(pair["trade_reversals"], ["a"])
        self.assertEqual(pair["changed_choices"], [])
        self.assertEqual(pair["picked_single"]["net_trade"], 100)
        self.assertEqual(pair["picked_parallel"]["net_trade"], -50)
        with self.assertRaisesRegex(ValueError, "settings"):
            compare_fronts(single, report({**parallel, "settings": {"seed": 7}}))
        with self.assertRaisesRegex(ValueError, "weights"):
            compare_fronts(single, {**report(parallel), "weights": "new"})
        with self.assertRaisesRegex(ValueError, "duplicate"):
            compare_fronts(single, report(parallel, parallel))
        with self.assertRaisesRegex(ValueError, "isolated"):
            compare_fronts(single, single)

    def test_volley_transfer_uses_only_shared_formations(self):
        def report(n, *keys):
            rows = [
                {
                    "fixture_hash": k,
                    "settings": {"seed": 1},
                    "fronts": n,
                    "first_order": {"later": n},
                    "issued": {"defend": n},
                    "alternative_trade": 2 - n,
                    "alternative_deaths": 0,
                    "omission_delta": n - 1,
                }
                for k in keys
            ]
            return {"weights": "frozen", "ranged_volley": {"trials": rows}}

        result = compare_fronts(report(1, "a", "b"), report(3, "a"))
        self.assertEqual(result["trade_reversals"], ["a"])
        self.assertEqual(result["single"]["issued"], {"defend": 1})
        self.assertEqual(result["parallel"]["first_order"], {"later": 3})
        self.assertEqual(result["parallel"]["extra_omitted_unit_orders"], 2)

    def test_hidden_history_keeps_geometry_contact_and_labels(self):
        row = self.sample()
        _, digest, context, movement, order, arrival = row
        warm = (
            "pro",
            digest,
            (*context[:2], "attack", "own base 1", *context[4:]),
            (movement[0], movement[1], True, 1, 2, True, 3, 4, movement[8]),
            order,
            arrival,
        )
        self.assertEqual(without_history(warm), ("pro", *row[1:]))

    def test_drop_entire_source_including_repeated_windows_and_skips(self):
        def row(name, value, picked=True):
            return {"key": name, "alternative_trade": value, "picked": picked}

        rows = [row("a", 100), row("a", -25), row("b", -50), row("c", 300, False)]
        self.assertEqual(leave_one_game_out(rows), [-50, 75])
        self.assertIsNone(leave_one_game_out(rows[:2]))
