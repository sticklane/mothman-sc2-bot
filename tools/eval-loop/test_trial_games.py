"""The regular SC2 worker owns at most one additional pair, on frozen inputs."""

import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import pair
from loop import digest, read


class TrialGames(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        self.root = home / "snapshots"
        self.runtime = home / "runtime"
        self.config = self.runtime / "release/trial.json"
        self.config.parent.mkdir(parents=True)
        self.trials = self.config.parent / "trials"
        self.fixed = [
            ("baseline", self.freeze("old")),
            ("candidate", self.freeze("challenger")),
        ]
        self.trial = {"active": True, **{arm: s.name for arm, s in self.fixed}}
        pair.save(self.config, self.trial)
        self.normal = [
            ("baseline", self.freeze("regular")),
            ("candidate", self.freeze("main")),
        ]
        self.calls = []
        self.fail = False
        for key, value in [
            ("HOME", home),
            ("ROOT", self.root),
            ("invoke", self.worker),
            ("arena_workers", lambda drill: 3),
            (
                "ladder_manifest",
                lambda lane, plan, n, cand: {
                    "matches": [
                        {
                            "bot": "Mothman-X",
                            "opponent": "visitor",
                            "map": "A",
                            "random_seed": n + 8,
                        }
                    ]
                },
            ),
            ("compare", lambda a, b, m: {"valid": 1, "expected": 1}),
        ]:
            self.enterContext(patch.object(pair, key, value))

    def freeze(self, text):
        stage = self.root / "new"
        (stage / "lib").mkdir(parents=True)
        (stage / "lib/logic.rkt").write_text(text)
        files = pair.index(stage)
        key = digest(files)
        dest = self.root / ("candidate-" + key[:20])
        pair.save(stage / "identity.json", files)
        pair.save(
            stage / ".snapshot_meta.json", {"rev_id": dest.name, "source_sha256": key}
        )
        (stage / ".ready").touch()
        stage.rename(dest)
        return dest

    def worker(self, script, snap=None, *args):
        if script != "ladder_worker.py":
            return
        out, manifest, *flags = args
        trial = self.trials in out.parents
        self.calls.append((trial, snap, out, read(manifest), flags))
        if self.fail and trial:
            raise RuntimeError("test worker failure")
        out.mkdir()
        pair.save(
            out / "summary.json",
            {
                "ladder_worker": {
                    "asset_pins": {},
                    "effective_manifest_sha256": "abc",
                    "baseline_zip_pins": {},
                }
            },
        )

    def batch(self, n=0):
        source = self.runtime / "runs" / f"{100 + n}-external"
        source.mkdir(parents=True)
        pair.save(source / "job.json", {"lane": "external", "number": n})
        pair.arena_job("external", self.normal, source, n, self.runtime / "plan")
        return source

    def test_rotations_follow_regular_jobs_and_keep_original_frozen_pair(self):
        for n in range(2):
            source = self.batch(n)
            folder = self.trials / "runs" / source.name
            calls = self.calls[-4:]
            self.assertEqual([c[0] for c in calls], [False, False, True, True])
            self.assertEqual([c[1] for c in calls[2:]], [s for arm, s in self.fixed])
            for trial, _, _, manifest, flags in calls:
                if trial:
                    self.assertEqual(manifest["matches"][0]["bot"], "Mothman-X2")
                    self.assertEqual(manifest["matches"][0]["cheese_profile"], "")
                else:
                    self.assertEqual(manifest, read(source / "fixtures.json"))
                self.assertEqual(manifest["matches"][0]["random_seed"], n + 8)
                self.assertEqual(flags[flags.index("--workers") + 1], 3)
            self.assertEqual(calls[2][-1][:2], ["--baseline", self.fixed[0][1]])
            self.assertEqual(
                calls[3][-1][-2:],
                ["--paired-reference", folder / "baseline/summary.json"],
            )
            self.assertEqual(
                read(folder / "comparison.json"), {"valid": 1, "expected": 1}
            )
            self.assertEqual(
                read(folder / "job.json")["candidate"], self.fixed[1][1].name
            )
            self.normal[1] = ("candidate", self.freeze("changed" + str(n)))
        events = list(
            map(json.loads, (self.trials / "events.jsonl").read_text().splitlines())
        )
        self.assertEqual(len(events), 2)
        for event in events:
            self.assertEqual(
                (event["event"], event["exit_code"], event["lane"]),
                ("completed", 0, "external"),
            )
            self.assertTrue(Path(event["path"]).is_absolute())
            for arm, snap in self.fixed:
                self.assertEqual(event[arm], snap.name)

    def test_failures_leave_regular_comparison_intact(self):
        self.fail = True
        with patch("builtins.print"):
            source = self.batch()
        self.assertEqual(read(source / "comparison.json")["valid"], 1)
        self.assertEqual(read(self.trials / "events.jsonl")["event"], "failed")

    def test_no_trial_when_missing_disabled_untrusted_or_identical(self):
        self.config.unlink()
        self.batch()
        with patch("builtins.print"):
            for n, change in enumerate(
                [
                    {"active": False},
                    {"active": "true"},
                    {"candidate": "../live"},
                    {"candidate": "candidate-" + "f" * 20},
                    {"baseline": self.trial["candidate"]},
                ],
                1,
            ):
                pair.save(self.config, self.trial | change)
                self.batch(n)
            pair.save(self.config, self.trial)
            pair.save(self.fixed[0][1] / "identity.json", {"forged": 1})
            self.batch(7)
        self.assertFalse(self.trials.exists())

    def test_redirected_snapshot_is_never_used(self):
        name = self.fixed[0][1]
        original = name.rename(self.root / "elsewhere")
        name.symlink_to(original, target_is_directory=True)
        with patch("builtins.print"):
            self.batch()
        self.assertFalse(self.trials.exists())
        self.assertFalse(any(t for t, *_ in self.calls))

    def test_failure_of_original_job_does_not_start_trial(self):
        with (
            patch.object(pair, "arena_pair", side_effect=RuntimeError("main failed")),
            patch("trial_games.after_external") as follow,
        ):
            with self.assertRaisesRegex(RuntimeError, "main failed"):
                self.batch()
            follow.assert_not_called()

    def test_rejects_drift_in_frozen_source_before_launch(self):
        (self.fixed[0][1] / "lib/logic.rkt").write_text("changed")
        with patch("builtins.print"):
            self.batch()
        self.assertFalse(any(t for t, *_ in self.calls))
        self.assertEqual(read(self.trials / "events.jsonl")["event"], "failed")

    def test_only_standard_challengers_in_screen(self):
        from trial_games import challenger_fixtures

        row = {
            "bot": "Mothman-ZC",
            "map": "A",
            "opponent": "visitor",
            "random_seed": 71,
            "cheese_profile": "rush",
            "cohort": "cheese_radar",
        }
        manifest = {
            "matches": [
                row,
                dict(row, bot="Mothman-Z"),
                dict(row, opponent="Mothman-Z2"),
            ],
            "game_minutes": 30,
        }
        result = challenger_fixtures(manifest)
        self.assertEqual(
            result["matches"],
            [dict(row, bot="Mothman-Z2", cheese_profile="", cohort="challenger")],
        )
        self.assertEqual(row["cheese_profile"], "rush")
        with (
            patch.object(pair, "arena_pair"),
            patch("trial_games.after_external") as follow,
        ):
            pair.arena_job("screen", [], self.runtime / "runs/8-screen", 0, None)
            follow.assert_called_once()

    def test_no_nested_dry_or_nonexternal_jobs(self):
        with (
            patch.object(pair, "arena_pair"),
            patch("trial_games.after_external") as follow,
        ):
            pair.arena_job("external", [], self.trials / "runs/6-external", 0, None)
            pair.arena_job(
                "external", [], self.runtime / "runs/7-external", 0, None, True
            )
            pair.arena_job("defense", [], self.runtime / "runs/8-defense", 0, None)
            follow.assert_not_called()

    def test_same_parent_run_cannot_start_trial_twice(self):
        source = self.batch()
        with patch.object(pair, "arena_pair") as run:
            pair.arena_job("external", self.normal, source, 0, self.runtime / "plan")
            self.assertEqual(run.call_count, 1)
