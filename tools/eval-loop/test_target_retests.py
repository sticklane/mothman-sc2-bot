"""Exercise retest scheduling and grading using small archived duel reports."""

import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import pair
from drill_worker import (
    DEFAULT_IMAGE,
    DEFAULT_MAP,
    prepare,
    repeat_starts,
    scenario_digest,
)
from loop import read, sha
from pair import save
from tactics import summarize
from tactics_test import report, scenario
from target_retests import compare_retest, duel_seed, plan_retest, previous_target


class RetestTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.base = self.root / "control"
        self.cand = self.root / "new"
        self.prior = self.root / "runs/1-target"
        self.out = self.root / "runs/2-target"
        self.plan = self.root / "plan"
        for p in (self.root / "maps", self.cand / "tools", self.plan):
            p.mkdir(parents=True)
        self.map = self.root / "maps" / DEFAULT_MAP
        self.map.write_bytes(b"map")
        self.runner = self.cand / "tools/sc2-tactics-arena.py"
        self.runner.write_text("--duel-seed --start-file")
        self.catalog = self.cand / "tools/arena-scenarios.json"
        save(
            self.catalog,
            {"scenarios": [{"id": name} for name in ("a", "b", "new", "retired")]},
        )
        self.ids = self.plan / "drills.json"
        save(self.ids, {"scenario_ids": ["a", "b", "new"]})
        manifest, _, _ = prepare(
            self.cand, self.root, None, self.catalog, 0, DEFAULT_IMAGE, self.ids
        )
        self.pins = {k: manifest[k] for k in ("runner_sha256", "catalog_sha256")}
        self.pins["map_sha256"] = sha(self.map)
        self.seed = duel_seed("target", 1)

        def row(sid):
            return scenario(
                sid,
                winner="Mothman-P2", p2_bot="live", rival_sha256="a" * 64,
                rival_accepted=3, p1_ability_accepted={"23": 2},
                duel_seed=self.seed,
                p1_start_xy=[9.5, 12.5],
                scenario_sha256=scenario_digest(manifest, {"id": sid}),
            )

        self.a, self.b = row("a"), row("b")
        rows = [self.a, self.b, row("retired")]
        self.write_run(self.prior, rows, rows)
        self.out.mkdir()
        save(
            self.root / "status.json",
            {"jobs": {"target": {"latest": str(self.prior), "count": 2}}},
        )

    def write_run(self, path, control, candidate):
        old = path == self.prior
        path.mkdir(parents=True, exist_ok=True)
        meta = {
            "lane": "target",
            "number": 1 if old else 2,
            "baseline": "control",
            "candidate": "old" if old else "new",
        }
        save(path / "job.json", meta)
        for arm, rows in (("baseline", control), ("candidate", candidate)):
            d = path / arm
            d.mkdir(exist_ok=True)
            save(
                d / "arena.json",
                report(*rows, opponent_mode="self", rev_id=meta[arm], commit_id=meta[arm], **self.pins),
            )
            pin = {
                "selection": "targeted",
                "status": "complete",
                "report_sha256": sha(d / "arena.json"),
            }
            if arm == "candidate":
                pin["paired_reference_sha256"] = sha(path / "baseline/arena.json")
            save(d / "manifest.json", pin)

    def plan_retest(self):
        prior = previous_target(self.root, 2)
        return plan_retest(prior, 2, self.base, self.cand, self.root, self.plan)

    def run_pair(self, lane="target", number=2, dry=True):
        with (
            patch.object(pair, "ARENA", self.root),
            patch.object(pair, "invoke") as invoke,
            patch("compile_snapshot.compile_snapshot"),
            patch.object(pair, "index", return_value={}),
        ):
            for snap in (self.base, self.cand):
                snap.mkdir(exist_ok=True)
                save(snap / "identity.json", {})
            pair.arena_pair(
                lane,
                [("baseline", self.base), ("candidate", self.cand)],
                self.out,
                number,
                self.plan,
                dry,
            )
            return [call.args for call in invoke.call_args_list]

    def test_retest_uses_frozen_job_supplements(self):
        save(self.out / "practice-ids.json", {"scenario_ids": ["a", "b", "new", "retired"]})
        self.run_pair()
        starts = read(self.out / "repeat-starts.json")
        self.assertEqual(set(starts), {"a", "b", "retired"})

    def test_retest_passes_only_coordinates_and_keeps_the_live_reference(self):
        self.write_run(self.out, [self.a, self.b], [self.a, self.b])
        first, second = self.run_pair(dry=False)
        for args in (first, second):
            self.assertEqual(args[args.index("--duel-seed") + 1], self.seed)
        self.assertNotIn("--paired-reference", first)
        self.assertNotIn("--repeat-starts", second)
        self.assertEqual(
            second[second.index("--paired-reference") + 1],
            self.out / "baseline/arena.json",
        )
        coords = first[first.index("--repeat-starts") + 1]
        self.assertEqual(read(coords), {"a": [9.5, 12.5], "b": [9.5, 12.5]})
        self.assertEqual(read(self.out / "retest.json")["matched"], 2)
        self.assertEqual(len(read(self.out / "comparison.json")), 2)

    def test_odd_batches_and_breadth_keep_rotating(self):
        for lane, n in (("target", 0), ("target", 3), ("drill", 2)):
            for args in self.run_pair(lane, n):
                self.assertEqual(
                    args[args.index("--duel-seed") + 1], duel_seed(lane, n)
                )
                self.assertNotIn("--repeat-starts", args)

    def test_reject_bad_start_files(self):
        starts = self.root / "positions.json"
        manifest = {"selection": "targeted", "scenario_ids": ["a", "b"], "duel_seed": 1}
        save(starts, {"b": [12, 14]})
        self.assertEqual(repeat_starts(starts, manifest), {"b": [12, 14]})
        for bad in (
            {},
            {"absent": [0, 0]},
            {"a": [True, 1]},
            {"a": [0, 0], "winner": "Mothman"},
        ):
            save(starts, bad)
            with self.assertRaises(ValueError):
                repeat_starts(starts, manifest)

    def test_no_reuse_after_input_or_archive_changes(self):
        for file in (
            self.map,
            self.runner,
            self.catalog,
            self.prior / "candidate/arena.json",
        ):
            with self.subTest(file=file):
                data = file.read_bytes()
                file.write_bytes(data + b" ")
                with self.assertRaises(ValueError):
                    self.plan_retest()
                file.write_bytes(data)
        save(
            self.prior / "baseline/manifest.json",
            {"selection": "targeted", "status": "partial"},
        )
        first, _ = self.run_pair()
        self.assertNotIn("--repeat-starts", first)
        self.assertEqual(first[first.index("--duel-seed") + 1], duel_seed("target", 2))
        self.assertIn("incomplete", read(self.out / "retest-skipped.json")["reason"])

    def test_old_mismatch_excluded_before_scheduling(self):
        self.write_run(
            self.prior, [self.a, self.b], [self.a, dict(self.b, p1_start_xy=[5, 6])]
        )
        self.assertEqual(set(self.plan_retest()["starts"]), {"a"})
        save(self.prior / "job.json", {"lane": "target", "number": 0})
        with self.assertRaisesRegex(ValueError, "wrong target"):
            self.plan_retest()

    def test_turret_drill_requires_observed_cover_and_same_tower_position(self):
        good = dict(self.a, turret_cover="mineral-line", turret_cover_valid=True, turret_xy=[141, 29])
        for changed in (dict(good, turret_xy=[142, 29]), dict(good, turret_cover_valid=False),
                        dict(good, turret_cover_valid=None), dict(good, turret_cover="distant")):
            with self.subTest(row=changed):
                self.write_run(self.prior, [good, self.b], [changed, self.b])
                self.assertEqual(set(self.plan_retest()["starts"]), {"b"})
        misplaced = dict(good, turret_cover_valid=False)
        self.write_run(self.prior, [misplaced], [misplaced])
        row = summarize(self.prior / "candidate/arena.json", self.prior / "baseline/arena.json")[0]
        self.assertEqual(row["result"], "excluded")
        self.assertIsNone(row["delta"])
        self.write_run(self.prior, [good], [good])
        self.assertEqual(set(self.plan_retest()["starts"]), {"a"})

    def test_four_way_grade_and_control_noise(self):
        plan = self.plan_retest()
        win = dict(
            self.a,
            winner="Mothman-P1",
            win_type="econ_pass",
            workers_lost=1,
            net_econ_score=510,
        )
        for change in (
            {"p1_start_xy": [4, 5]},
            {"duel_seed": 3},
            {"timed_out": True},
            {"scenario_sha256": "other"},
        ):
            with self.subTest(change=change):
                altered = dict(self.b, **change)
                self.write_run(self.out, [win, altered], [win, altered])
                current = summarize(
                    self.out / "candidate/arena.json", self.out / "baseline/arena.json"
                )
                result = compare_retest(plan, self.out, current)
                self.assertEqual(result["matched"], 1)
                self.assertEqual(result["control_changes"], 1)
                a, b = result["rows"]
                self.assertEqual(a["delta"], 1)
                self.assertEqual(a["metrics"]["previous"]["workers_lost"], 3)
                self.assertEqual(a["metrics"]["current"]["workers_lost"], 1)
                self.assertIsNone(b["delta"])
                self.assertTrue(b["excluded"])
                self.assertEqual(current[0]["delta"], 0)
