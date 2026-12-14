import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from progress import progress


class ProgressTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.job = self.root / "job"
        self.plan = self.root / "plan"
        self.snapshot = self.root / "snapshot"
        self.meta = {
            "path": self.job,
            "plan": self.plan,
            "number": 0,
            "baseline": self.snapshot,
            "candidate": self.snapshot,
        }

    def write(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def save(self, path, value):
        self.write(path, json.dumps(value))

    def counts(self, lane):
        return [
            (row["done"], row["total"], row["state"])
            for row in progress({**self.meta, "lane": lane})
        ]

    def test_macro_waits_for_suite_artifact(self):
        self.write(
            self.snapshot / "lib/headless-macro-sim.rkt",
            "(define CANONICAL-MACRO-SIM-SCRIPTS '(one\n two))",
        )
        arm = self.job / "baseline"
        attempt = arm / "attempt-test"
        self.write(attempt / "simulation.log", "$ ['racket', 'macro.rkt']\n")
        self.assertEqual(
            self.counts("macro"), [(0, 6, "Running suite"), (0, 6, "Waiting")]
        )
        self.save(
            arm / "result.json",
            {"summary": {"trajectories_run": 6}, "status": "diagnostic_failed"},
        )
        self.assertEqual(self.counts("macro")[0], (6, 6, "Diagnostic failed"))

    def test_histogram_counts_completed_episode_json(self):
        self.write(
            self.snapshot / "tools/fullstack-pro-histogram-sim.rkt",
            """
(define EPISODE-MATRIX
  (list (sim-episode-spec 'one 'matchup)
        (sim-episode-spec 'two 'matchup)))
(define OTHER (sim-episode-spec 'excluded 'stress))
""",
        )
        arm = self.job / "baseline"
        scratch = arm / "attempt-test/tmp/mothman-pro-hist-sim-test"
        self.save(scratch / "one.json", {"episode_id": "one"})
        self.write(scratch / "two.json", '{"episode_id":')
        self.assertEqual(self.counts("histogram")[0], (1, 2, "Running episodes"))
        self.save(arm / "result.json", {"summary": {"episodes_count": 2}})
        self.assertEqual(self.counts("histogram")[0], (2, 2, "Complete"))

    def test_drills_counts_only_completed_unique_expected_records(self):
        self.save(self.plan / "drills.json", {"scenario_ids": ["a", "b"]})
        self.save(self.plan / "shards.json", {"shards": [["a", "b"], ["c"]]})
        arm = self.job / "baseline"
        self.write(
            arm / "stream/scenarios.jsonl",
            '{"scenario_id":"a"}\n{"id":"a"}\n{"id":"other"}\n{"id":"b"}',
        )
        for lane in ("drill", "target"):
            self.assertEqual(
                self.counts(lane), [(1, 2, "Running drills"), (0, 2, "Waiting")]
            )
        self.save(
            arm / "manifest.json", {"scenario_ids": ["a", "b"], "status": "partial"}
        )
        self.assertEqual(self.counts("drill")[0], (1, 2, "Partial result"))

    def test_every_ladder_lane_uses_arm_specific_completed_matches(self):
        self.save(self.job / "fixtures.json", {"matches": [{}, {}, {}]})
        lines = []
        for arm, indices in (("baseline", [1, 3, 3]), ("candidate", [1])):
            lines += [
                "[SC2-ARENA] Starting 3 real SC2 matches (concurrency=1)",
                f"[SC2-ARENA] Run directory: {self.job / arm / 'arena/runs/ladder'}",
            ]
            lines.extend(
                f"[{idx:02}/03] A(P) vs B(Z) on Map -> W (Victory) | 1 loops (0.1m)"
                for idx in indices
            )
        self.write(self.job / "worker.log", "\n".join(lines) + "\n")
        for lane in ("screen", "external", "attack", "defense", "confirm"):
            self.assertEqual(
                self.counts(lane),
                [(2, 3, "Running matches"), (1, 3, "Running matches")],
            )
        self.save(self.job / "baseline/summary.json", {"matches": [{}, {}, {}]})
        self.assertEqual(self.counts("screen")[0], (3, 3, "Complete"))

    def test_ladder_can_compute_last_chunk_before_publication(self):
        self.save(self.plan / "attack.json", {"matches": [{} for _ in range(7)]})
        self.meta["number"] = 2
        self.assertEqual(self.counts("attack"), [(0, 1, "Waiting"), (0, 1, "Waiting")])

    def test_missing_meta_and_in_progress_metadata_are_safe(self):
        self.assertEqual([row["done"] for row in progress(None)], [0, 0])
        self.write(self.job / "baseline/manifest.json", "{\n")
        self.assertEqual(
            self.counts("drill"), [(0, None, "Waiting"), (0, None, "Waiting")]
        )


if __name__ == "__main__":
    unittest.main()
