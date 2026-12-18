import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from drill_worker import write_json
from escape_review import aggregate, timing
from loop import read
from practice_series import execute, series


class EscapeTests(unittest.TestCase):
    def trace(self, moves, death=90, ability=42):
        row = {
            "start_loop": 72,
            "two_base_setup": {
                "main": {"xy": [10, 10], "workers": 1},
                "natural": {"xy": [30, 30], "workers": 4},
            },
        }
        events = [
            {
                "_event": "SUnitBornEvent",
                "_gameloop": 20,
                "m_unitTagIndex": i,
                "m_unitTagRecycle": 2,
                "m_x": 30 if i < 4 else 10,
                "m_y": 30 if i < 4 else 10,
                "m_controlPlayerId": 2 if i == 5 else 1,
                "m_unitTypeName": b"Reaper" if i == 5 else b"Probe",
            }
            for i in range(6)
        ]
        if death is not None:
            events.append(
                {
                    "_event": "SUnitDiedEvent",
                    "_gameloop": death,
                    "m_unitTagIndex": 5,
                    "m_unitTagRecycle": 2,
                }
            )
        events.append(
            {
                "_event": "SUnitDiedEvent",
                "_gameloop": 92,
                "m_unitTagIndex": 0,
                "m_unitTagRecycle": 2,
            }
        )
        orders = [
            (
                t,
                tags,
                {
                    "m_abil": {"m_abilLink": ability, "m_abilCmdIndex": 0},
                    "m_data": {"TargetPoint": {"x": 4096 * x, "y": 40960}},
                },
            )
            for t, tags, x in moves
        ]
        return timing(row, events, lambda i, recycle: i * 10 + recycle, orders)

    def test_move_requires_half_of_original_cohort_heading_to_main(self):
        orders = [
            (60, {2, 12}, 10),
            (80, {2, 42, 11}, 10),
            (85, {2, 12}, 30),
            (91, {2, 12}, 10),
        ]
        self.assertEqual(self.trace(orders)["delay_loops"], 1)
        self.assertEqual(self.trace(orders, death=94)["delay_loops"], -3)
        self.assertIsNone(self.trace(orders, death=None)["delay_loops"])
        self.assertIsNone(self.trace([])["delay_loops"])

    def test_main_attack_requires_a_kill_and_a_main_worker(self):
        orders = [(90, {42}, 10), (92, {12}, 10), (96, {42, 22}, 10)]
        result = self.trace(orders, ability=45)
        self.assertEqual(
            result["main_attacks_after_kill"],
            [{"loop": 96, "point": [10, 10], "tags": [42]}],
        )
        self.assertIsNone(
            self.trace(orders, death=None, ability=45)["main_attacks_after_kill"]
        )
        self.assertEqual(self.trace(orders)["main_attacks_after_kill"], [])
        self.assertEqual(
            self.trace([(92, {500}, 30)], ability=717)["recall_orders"],
            [{"loop": 92, "point": [30, 10]}],
        )

    def test_casualty_trace_includes_redirection_until_death(self):
        result = self.trace([(89, {2, 12}, 10), (91, {2}, 30), (93, {2}, 10)])
        (loss,) = result["natural_casualties"]
        self.assertEqual((loss["tag"], loss["death"]), (2, 92))
        self.assertEqual([o["loop"] for o in loss["orders"]], [89, 91])
        self.assertEqual(result["move"], 89)

    def test_scoring_and_timing_use_different_denominators(self):
        def pair(n, matched, delay):
            return dict(
                matched=matched,
                folder=str(n),
                **{
                    arm: {
                        "snapshot": arm,
                        "sha256": f"{arm}{n}",
                        "workers_lost": n,
                        "minerals_gathered": 100,
                        "net_econ_score": 10,
                        "main_mining_pct": n * 10,
                        "natural_mining_pct": 50,
                        "main_attacks_after_kill": None
                        if n == 2 and arm == "baseline"
                        else [n],
                        "recall_orders": [],
                        "delay_loops": delay if arm == "baseline" else 8,
                    }
                    for arm in ("baseline", "candidate")
                },
            )

        pairs = [pair(1, True, 50), pair(2, True, None), pair(8, False, 42)]
        self.assertIsNone(aggregate(pairs[2:])["totals"]["baseline"]["workers_lost"])
        report = aggregate(pairs)
        self.assertEqual((report["matched"], report["timed"]), (2, 1))
        self.assertEqual(report["totals"]["candidate"]["workers_lost"], 3)
        self.assertEqual(report["totals"]["candidate"]["delays"], [8])
        self.assertEqual(report["both_killed_reaper"], 1)
        self.assertEqual(report["totals"]["candidate"]["main_attacks_after_kill"], 1)
        self.assertEqual(report["totals"]["baseline"]["mean_main_mining_pct"], 15)
        self.assertEqual(report["totals"]["candidate"]["recall_orders"], 0)
        with self.assertRaisesRegex(ValueError, "reused replay"):
            aggregate(pairs + pairs)
        pairs[-1]["baseline"]["snapshot"] = "different"
        with self.assertRaisesRegex(ValueError, "distinct revisions"):
            aggregate(pairs)

    def test_series_plans_all_pairs_before_execution(self):
        with (
            tempfile.TemporaryDirectory() as d,
            patch("practice_series.practice.plan") as plan,
            patch("practice_series.practice.run") as run,
        ):
            plan.return_value = (Path(d) / "pair", {})
            root = series(Path(d), [1, 2], [[3, 4], [5, 6]], "old", "new", "shared")
            self.assertEqual(plan.call_count, 4)
            run.assert_not_called()
            self.assertEqual(
                [p["seed"] for p in read(root / "pairs.json")], [1, 1, 2, 2]
            )

    def test_only_scored_exclusions_continue(self):
        with (
            tempfile.TemporaryDirectory() as d,
            patch("practice_series.practice.run", side_effect=RuntimeError),
        ):
            folder = Path(d)
            with self.assertRaises(RuntimeError):
                execute(folder, {})
            write_json(folder / "comparison.json", [{"delta": None}])
            execute(folder, {})
