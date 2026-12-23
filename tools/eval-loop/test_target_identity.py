import json
import tempfile
import unittest
from pathlib import Path

from target_identity import _sha, exposure, target_identity


class TargetIdentityTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.baseline = root / "baseline"
        self.candidate = root / "candidate"
        self.plan = root / "plan"
        self.worker = root / "worker"
        for directory in (self.baseline, self.candidate, self.plan, self.worker):
            directory.mkdir()
        self.files = {
            "lib/bot-runtime.rkt": "a" * 64,
            "tools/sc2-tactics-arena.py": "b" * 64,
        }
        self.write(self.baseline / "identity.json", self.files)
        self.write(self.candidate / "identity.json", self.files)
        self.details = {
            "changes": [],
            "replay_evidence": {},
            "reasons": {"a": ["anchor"]},
        }
        self.write(self.plan / "details.json", self.details)
        self.write(self.plan / "drills.json", {"scenario_ids": ["a"]})
        self.write(self.plan / "shards.json", {"shards": [["a"]]})
        (self.plan / "ready").touch()

    @staticmethod
    def write(path, data):
        path.write_text(json.dumps(data), encoding="utf-8")

    def identity(self, **kwargs):
        return target_identity(self.baseline, self.candidate, self.plan, **kwargs)

    def test_known_native_experiment_leaves_same_target_identity(self):
        initial = self.identity(worker=self.worker)
        native = "tools/eval-loop/native_match.py"
        self.write(self.candidate / "identity.json", {**self.files, native: "c" * 64})
        self.write(self.plan / "details.json", {**self.details, "changes": [native]})
        (self.worker / "native_match.py").write_text("# standalone")
        self.assertEqual(self.identity(worker=self.worker), initial)

    def test_unknown_paths_and_both_runtime_arms_are_retained(self):
        initial = self.identity()
        for snapshot, path in (
            (self.baseline, "lib/bot-runtime.rkt"),
            (self.candidate, "lib/bot-runtime.rkt"),
            (self.candidate, "tools/eval-loop/target_retests.py"),
            (self.candidate, "tools/eval-loop/native_future.py"),
            (self.candidate, "tools/sc2-tactics-arena.py"),
            (self.candidate, "tools/arena-scenarios.json"),
        ):
            with self.subTest(snapshot=snapshot, path=path):
                self.write(snapshot / "identity.json", {**self.files, path: "c" * 64})
                self.assertNotEqual(self.identity(), initial)
                self.write(snapshot / "identity.json", self.files)

    def test_plan_and_installed_worker_changes_are_retained(self):
        initial = self.identity(worker=self.worker)
        (self.worker / "target_retests.py").write_text("# change")
        self.assertNotEqual(self.identity(worker=self.worker), initial)
        (self.worker / "target_retests.py").unlink()

        initial = self.identity()
        self.write(self.plan / "screen.json", {"matches": []})
        self.assertEqual(self.identity(), initial)
        self.write(
            self.plan / "details.json", {**self.details, "replay_evidence": {"a": 1}}
        )
        self.assertNotEqual(self.identity(), initial)
        self.write(self.plan / "details.json", self.details)
        self.write(self.plan / "drills.json", {"scenario_ids": ["b"]})
        self.assertNotEqual(self.identity(), initial)

    def test_keeps_match_manifests_for_legacy_replanning(self):
        self.write(self.plan / "details.json", {"changes": []})
        initial = self.identity()
        self.write(self.plan / "screen.json", {"matches": []})
        self.assertNotEqual(self.identity(), initial)

    def test_explicit_frozen_inputs_are_hashed_and_required(self):
        retest = self.plan.parent / "retest-plan.json"
        with self.assertRaises(FileNotFoundError):
            self.identity(inputs={"retest": retest})
        self.write(retest, {"seed": 19})
        first = self.identity(inputs={"retest": retest})
        self.write(retest, {"seed": 21})
        self.assertNotEqual(self.identity(inputs={"retest": retest}), first)

    def test_rejects_incomplete_plan(self):
        (self.plan / "ready").unlink()
        with self.assertRaisesRegex(ValueError, "not ready"):
            self.identity()

    def test_exposure_distinguishes_a_retest_from_another_bot_version(self):
        self.check_exposure(False)

    def test_opening_orders_detect_a_changed_repeat_at_relative_loop(self):
        self.check_exposure(True)

    def check_exposure(self, both):
        root = self.worker.parent
        previous = None
        paths = []
        for index in range(2):
            job = root / f"run-{index}"
            paths.append(job)
            (job / "candidate").mkdir(parents=True)
            self.write(
                job / "job.json",
                {
                    "lane": "target",
                    "revision": str(index),
                    "candidate": "candidate",
                    "baseline": "baseline",
                    "plan": str(self.plan),
                },
            )
            self.write(job / "comparison.json", [])
            unit = {
                "type": "Marine",
                "x": 2,
                "y": 3,
                "hp": 45,
                "shield": 0,
                "energy": 0,
                "tag": 10 + index,
            }
            snapshot = {
                "p1": [unit],
                "p2": [unit],
                "loop": 4,
                "p2_loop": 4,
                "p2_source": "owner",
            }
            row = {
                "bot": "T",
                "id": "fight",
                "scenario_sha256": "fixed",
                "effective_map": "map",
                "p1_start_xy": [1, 2],
                "arena_cx": 3,
                "arena_cy": 4,
                "duel_seed": 7,
                "start_loop": 4,
                "fight_snapshots": {"start": snapshot},
            }
            if index or both:
                offset = index * 10
                row["start_loop"] += offset
                snapshot["loop"] += offset
                snapshot["p2_loop"] += offset
                row["p1_opening_orders"] = [
                    {"loop": 4 + offset, "ability": 23, "destination": [2, 3]},
                    {"loop": 8 + offset, "ability": 23, "destination": [2, 3 + index]},
                ]
            report = job / "candidate/arena.json"
            self.write(
                report,
                {
                    "rev_id": "candidate",
                    "engine": "E",
                    "runner_sha256": "r",
                    "catalog_sha256": "c",
                    "map_sha256": "m",
                    "scenarios": [row],
                },
            )
            self.write(
                job / "candidate/manifest.json",
                {"status": "complete", "report_sha256": _sha(report)},
            )
            if previous:
                self.write(
                    job / "retest.json",
                    {
                        "previous": str(previous),
                        "rows": [
                            {
                                "id": "fight",
                                "delta": 1,
                                "control_delta": 0,
                                "excluded": [],
                            }
                        ],
                    },
                )
            previous = job
        result = exposure(paths, root)
        self.assertEqual(result["rows"], 2)
        self.assertEqual(result["including_requested_seed"], 1)
        self.assertEqual(result["retests"]["same_offsets_same_state_changed"], 1)
        self.assertEqual(result["retests"]["relative_score_changed"], 1)
        change = result["changed_result_same_observed_start"][0]
        if both:
            self.assertEqual(change["evidence"], "opening_orders")
            self.assertEqual(change["prior_samples_equal"], 1)
            self.assertEqual(change["current_order"]["loop"], 4)
            self.assertFalse(change["captured_orders_equal"])
        else:
            self.assertEqual(change["evidence"], "ability_samples")
            self.assertIsNone(change["current_order"])
        self.write(report, {})
        with self.assertRaisesRegex(ValueError, "unverified"):
            exposure(paths, root)


if __name__ == "__main__":
    unittest.main()
