import functools
import operator
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import scheduler as s
from health import render
from loop import compare
from pair import chunk, delta, save


class SchedulerTests(unittest.TestCase):
    def setUp(self):
        self.state = {
            "jobs": {},
            "revision": "r",
            "active": {},
            "heartbeat": s.utc(),
            "status": "running",
        }

    def test_cpu_due_and_fairness(self):
        state = self.state
        self.assertEqual(s.choose("cpu", state, 100), "macro")
        state["jobs"]["macro"] = {"started": 2, "finished": 3, "revision": "r"}
        self.assertEqual(s.choose("cpu", state, 100), "histogram")
        state["jobs"]["histogram"] = {"started": 4, "finished": 5, "revision": "r"}
        self.assertIsNone(s.choose("cpu", state, 100))
        self.assertEqual(s.choose("cpu", state, 3604), "macro")
        state["revision"] = "new"
        self.assertEqual(s.choose("cpu", state, 100), "macro")

    def test_sweep(self):
        for total, size in [(184, 4), (18, 3), (24, 4)]:
            rows = list(range(total))
            self.assertEqual(
                functools.reduce(
                    operator.iadd,
                    (chunk(rows, i, size) for i in range(total // size)),
                    [],
                ),
                rows,
            )
            self.assertEqual(chunk(rows, total // size, size), rows[:size])

    def test_confirm(self):
        state = self.state
        for k in s.LANES["sc2"][:-1]:
            state["jobs"][k] = {"retry": 200, "target": "r"}
        self.assertIsNone(s.choose("sc2", state, 100))
        state["confirm"] = "r"
        self.assertEqual(s.choose("sc2", state, 100), "confirm")
        state["jobs"]["confirm"] = {"confirmed": "r"}
        self.assertIsNone(s.choose("sc2", state, 100))

    @patch("scheduler.event")
    def test_completion(self, _):
        with tempfile.TemporaryDirectory() as tmp:
            state = self.state
            job = state["jobs"]["screen"] = {"target": "r"}
            meta = {"lane": "screen", "revision": "r", "path": tmp, "number": 0}
            state["active"]["sc2"] = meta
            s.finish(state, "sc2", 2)
            self.assertEqual(job["failures"], 1)
            self.assertNotIn("count", job)
            for valid in (1, 2):
                state["active"]["sc2"] = meta
                save(
                    Path(tmp) / "comparison.json",
                    {"valid": valid, "expected": 2, "delta": 1, "faults": []},
                )
                s.finish(state, "sc2", 0)
                self.assertEqual(state.get("confirm"), "r" if valid == 2 else None)
            self.assertEqual(job["failures"], 0)
            state["sc2_blocker"] = "<script>unsafe</script>"
            render(state, s.LANES, Path(tmp))
            self.assertNotIn("<script>unsafe", (Path(tmp) / "index.html").read_text())

    def test_macro_failure_is_data(self):
        row = {
            "selection": {},
            "trajectories_run": 1,
            "trajectories": [{"race": "Protoss", "script": "test", "passed": False}],
        }
        control = dict(row, trajectories=[dict(row["trajectories"][0], passed=True)])
        self.assertEqual(
            delta("macro", control, row)["regressions"], [("Protoss", "test")]
        )
        with self.assertRaises(ValueError):
            delta("macro", control, dict(row, selection={"x": 1}))

    def test_source_mode(self):
        data = {
            "image": "x",
            "max_game_time": 100,
            "max_frame_time": 100,
            "timeout_sec": 1,
            "mothman_mode": "source",
            "concurrency": 1,
            "matches": [],
        }
        plan = {
            "matches": [
                {
                    "bot": "a",
                    "opponent": "b",
                    "map": "m",
                    "random_seed": 3,
                    "p1_mode": "source",
                }
            ]
        }
        self.assertEqual(compare(data, data, plan)["valid"], 0)
        plan["matches"][0]["p1_mode"] = "zip"
        with self.assertRaises(ValueError):
            compare(data, data, plan)


class DashboardTests(unittest.TestCase):
    def test_actual_outcomes(self):
        from health import outcome

        axis = "axis_C_multiprong_rotation"
        metric = "enemy_workers_killed_pre10m"
        data = {
            arm: {axis: {metric: {"n": 5, "mean": mean}}}
            for arm, mean in [("baseline", 12), ("candidate", 0)]
        }
        self.assertIn("12 → 0", outcome("histogram", data))
        self.assertIn(
            "New failures in Z early rush",
            outcome("macro", {"regressions": [["Z", "early-rush"]], "recoveries": []}),
        )
        drills = [
            {
                "id": "sc2-real-t01-rush",
                "result": "loss",
                "baseline_result": "loss",
                "delta": 0,
            },
            {"delta": None},
        ]
        self.assertIn("Both lost rush", outcome("target", drills))
        self.assertIn("could not be compared", outcome("target", drills))

    def test_recent_results(self):
        import json

        from health import history

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            event = {
                "time": s.utc(),
                "lane": "macro",
                "path": tmp,
                "revision": "older",
                "event": "completed",
            }
            save(
                root / "comparison.json",
                {"regressions": [], "recoveries": [], "candidate_failed": 0},
            )
            (root / "events.jsonl").write_text(
                json.dumps(event)
                + "\n"
                + json.dumps(dict(event, event="failed", revision="new"))
                + "\n{"
            )
            page = history(root, "new")
            self.assertLess(
                page.index("Run failed"), page.index("Both versions passed")
            )
            self.assertIn("No completed comparison", page)


if __name__ == "__main__":
    unittest.main()
