"""The regular SC2 worker owns at most one additional pair, on frozen inputs."""

import fcntl
import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import pair
import trial_games
from ladder_worker import match_limits
from loop import digest, read


class TrialGames(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name) / "eval-loop"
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
                lambda lane, plan, n, cand, *, workers: {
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
                self.assertEqual(
                    match_limits(manifest), (60480, 1350) if trial else (40320, 900)
                )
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

    def test_publisher_and_worker_serialize_claim_only(self):
        lock_path = self.config.parent / "lock"
        claim = trial_games.claim_fixtures
        run = trial_games.run_trial
        steps = []

        def claiming(*args):
            with lock_path.open("a") as lock, self.assertRaises(BlockingIOError):
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            steps.append("claim")
            return claim(*args)

        def running(release, run_pair, job, snaps, folder, fixtures):
            with lock_path.open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.assertEqual(read(folder / "job.json"), job)
            steps.append("run")
            return run(release, run_pair, job, snaps, folder, fixtures)

        with (
            patch.object(trial_games, "claim_fixtures", claiming),
            patch.object(trial_games, "run_trial", running),
        ):
            self.batch()
        self.assertEqual(steps, ["claim", "run"])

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

    def test_no_nested_dry_or_confirmation_jobs(self):
        with (
            patch.object(pair, "arena_pair"),
            patch("trial_games.after_external") as follow,
        ):
            pair.arena_job("external", [], self.trials / "runs/6-external", 0, None)
            pair.arena_job(
                "external", [], self.runtime / "runs/7-external", 0, None, True
            )
            pair.arena_job("confirm", [], self.runtime / "runs/8-confirm", 0, None)
            follow.assert_not_called()

    def test_same_parent_run_cannot_start_trial_twice(self):
        source = self.batch()
        with patch.object(pair, "arena_pair") as run:
            pair.arena_job("external", self.normal, source, 0, self.runtime / "plan")
            self.assertEqual(run.call_count, 1)

    def test_balance_spares_and_stop_at_fixed_sample(self):
        from trial_games import trial_batch

        def fixture(bot, seed, opponent="guest"):
            return {
                "bot": "Mothman-" + bot,
                "opponent": opponent,
                "map": "A",
                "random_seed": seed,
            }

        first = fixture("P", 7)
        regular = {"matches": [first, fixture("Z", 8)], "game_minutes": 30}
        pool = [
            fixture("X2", 8),
            fixture("X2", 9, "fresh"),
            fixture("P2", 7),
            fixture("Z2", 8),
            fixture("T2", 11),
        ]
        accepted = [["Mothman-P2", "guest", "A", 7], ["Mothman-T2", "guest", "A", 10]]
        chosen = trial_batch(regular, accepted, pool, 4)
        self.assertEqual([r["random_seed"] for r in chosen["matches"]], [8, 9])
        full = trial_batch(regular, accepted, pool, 48)
        self.assertEqual(
            sorted(r["random_seed"] for r in full["matches"]), [8, 8, 9, 11]
        )
        self.assertEqual(trial_batch(regular, accepted, pool, 2)["matches"], [])
        self.assertEqual(regular["matches"][0], first)
        # Last batch is fixed before play, even when the scheduled set is larger.
        regular["matches"] = [fixture("P", 20), fixture("X", 21)]
        self.assertEqual(
            trial_batch(regular, accepted, pool, 3)["matches"][0]["bot"], "Mothman-X2"
        )
        pool = [fixture("T2", i) for i in range(50, 80)]
        self.assertEqual(len(trial_batch(regular, [], pool, 48)["matches"]), 12)

    def test_spares_come_only_from_matching_external_plan(self):
        from trial_games import reserve_fixtures

        policy = {
            "confirmation_opponents": ["reserved"],
            "confirmation_maps": ["held"],
            "map_replacements": {"visitor": {"A": "B"}},
        }
        pair.save(self.runtime.parent / "policy.json", policy)
        plan = self.runtime / "plans/block"
        plan.mkdir(parents=True)
        job = {"plan": str(plan)}
        row = {
            "bot": "Mothman-P2",
            "opponent": "visitor",
            "map": "A",
            "random_seed": 1,
            "p1_mode": "source",
        }
        pair.save(
            plan / "details.json",
            {"policy": digest(policy), "maps": {"A": 1, "B": 2, "held": 3}},
        )
        pair.save(
            plan / "external.json",
            {
                "matches": [
                    row,
                    dict(row, opponent="reserved"),
                    dict(row, map="held"),
                    dict(row, map="gone"),
                    dict(row, bot="Mothman-ZC"),
                    dict(row, p2_cheese_profile="rush"),
                ]
            },
        )
        self.assertEqual(reserve_fixtures(self.runtime, job), [dict(row, map="B")])
        pair.save(self.runtime.parent / "policy.json", dict(policy, epoch="different"))
        self.assertEqual(reserve_fixtures(self.runtime, job), [])

    def coverage_plan(self):
        policy = {"confirmation_opponents": ["reserved"], "confirmation_maps": []}
        roster = {
            str(i): {"name": str(i), "race": race, "elo": elo}
            for i, (race, elo) in enumerate(
                (race, elo) for elo in (1100, 1400, 1570, 1710) for race in "PTZ"
            )
        }
        home = self.runtime.parent
        (home.parent / "bots").mkdir(exist_ok=True)
        pair.save(home.parent / "bots/roster.json", list(roster.values()))
        pair.save(home / "policy.json", policy)
        plan = self.runtime / "plans/block"
        plan.mkdir(parents=True)
        pair.save(
            plan / "details.json",
            {"policy": digest(policy), "maps": {"A": 1}, "roster": digest(roster)},
        )
        rows = [
            {
                "bot": "Mothman-" + slot + "2",
                "map": "A",
                "random_seed": 1 + int(foe),
                "p1_mode": "source",
                "opponent": foe,
            }
            for foe in roster
            for slot in "PTZX"
        ]
        pair.save(plan / "external.json", {"matches": rows})
        return plan, roster

    def test_attack_and_defense_only_lend_the_slot_to_coverage_v2(self):
        from trial_games import COVERAGE, LEGACY_COVERAGE, coverage_batch

        plan, _ = self.coverage_plan()
        trial = dict(self.trial, sampling=COVERAGE)
        original = pair.arena_pair
        for i, lane in enumerate(("attack", "defense")):
            source = self.runtime / "runs" / f"{300 + i}-{lane}"
            source.mkdir(parents=True)
            job = {"lane": lane, "plan": str(plan), "number": i}
            pair.save(source / "job.json", job)
            pair.save(source / "comparison.json", {"delta": 1 if i else -1})
            own = {"bot": "Mothman-PC", "opponent": "Mothman-Z2", "map": "A"}
            pair.save(source / "fixtures.json", {"game_minutes": 30, "matches": [own]})
            folder = self.trials / "runs" / source.name
            expected = coverage_batch(self.runtime, job, trial, [], 48)

            def run_trial(*args, **kwargs):
                if "trial_fixtures" in kwargs:
                    return original(*args, **kwargs)

            with patch.object(pair, "arena_pair", run_trial):
                for config in (self.trial, dict(trial, sampling=LEGACY_COVERAGE)):
                    pair.save(self.config, config)
                    pair.arena_job(lane, [], source, i, plan)
                    self.assertFalse(folder.exists())
                pair.save(self.config, trial)
                with patch("rollout.after_batch") as report:
                    pair.arena_job(lane, [], source, i, plan)
                    report.assert_called_once_with(self.config.parent)
            self.assertEqual(read(folder / "fixtures.json"), dict(expected, game_minutes=45))
            self.assertEqual(read(folder / "job.json")["lane"], "external")
            self.assertEqual(read(source / "fixtures.json")["matches"], [own])

    def test_new_trial_uses_plan_not_result_selected_parent_matches(self):
        from collections import Counter

        from trial_games import COVERAGE, after_external, coverage_batch

        trial = dict(self.trial, sampling=COVERAGE)
        plan, roster = self.coverage_plan()
        # The parent includes a recheck opponent outside the unadapted plan.
        self.config.unlink()
        source = self.batch()
        job = dict(read(source / "job.json"), plan=str(plan))
        pair.save(source / "job.json", job)
        pair.save(self.config, trial)
        with patch("rollout.after_batch"):
            after_external(source, self.root, pair.arena_pair)
        manifest = self.calls[-1][3]
        self.assertEqual(len(manifest["matches"]), 24)
        chosen = manifest["matches"][:12]
        self.assertEqual(manifest["sampling"], COVERAGE)
        self.assertEqual(manifest["game_minutes"], 45)
        self.assertEqual(Counter(r["opponent"] for r in chosen), Counter(roster.keys()))
        self.assertEqual(
            Counter(r["bot"] for r in chosen), {"Mothman-" + s + "2": 3 for s in "PTZX"}
        )
        self.assertEqual(
            {(r["bot"][-2], roster[r["opponent"]]["race"]) for r in chosen},
            {(entry, race) for entry in "PTZX" for race in "PTZ"},
        )
        self.assertEqual(roster[chosen[0]["opponent"]]["elo"], 1710)
        accepted = [
            [r[k] for k in ("bot", "opponent", "map", "random_seed")] for r in chosen
        ]
        # Replay the two original rotations without the new batch in history.
        legacy = dict(trial, sampling="coverage-v1")
        with patch.object(Path, "glob", return_value=[]):
            first = coverage_batch(self.runtime, job, legacy, [], 48)
            second = coverage_batch(self.runtime, job, legacy, accepted, 48)
            self.assertEqual(first["sampling"], legacy["sampling"])
            self.assertEqual(first["matches"] + second["matches"], manifest["matches"])
            partial = coverage_batch(self.runtime, job, trial, [], 17)
            self.assertEqual(partial["matches"], manifest["matches"][:17])
        with self.assertRaisesRegex(ValueError, "unknown trial sampling"):
            coverage_batch(self.runtime, job, dict(trial, sampling="unknown"), [], 48)
        # Censored starts stay behind still-untried alternatives.
        remaining = coverage_batch(self.runtime, job, trial, accepted[1:], 12)
        self.assertEqual(
            remaining, coverage_batch(self.runtime, job, trial, accepted[1:][::-1], 12)
        )
        self.assertEqual(len(remaining["matches"]), 1)
        self.assertNotIn(remaining["matches"][0], chosen)
        self.assertEqual(remaining["matches"][0]["bot"], chosen[0]["bot"])
        self.assertEqual(
            coverage_batch(self.runtime, job, trial, accepted, 12)["matches"], []
        )
        pair.save(self.runtime.parent.parent / "bots/roster.json", [])
        with self.assertRaisesRegex(ValueError, "roster changed"):
            coverage_batch(self.runtime, job, trial, [], 12)
