import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import arena_release as release
import rollout
from loop import read


class RolloutTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.state = Path(temp.name) / "release"
        self.uploads = dict.fromkeys(release.NAMES, "2026-12-17T21:00:00Z")
        self.ref = {"snapshot": "old", "source": "original", "uploads": self.uploads}
        release.save(self.state / "reference.json", self.ref)
        self.trial = {
            "active": True,
            "candidate": "fixed",
            "baseline": "old",
            "head": "a" * 40,
            "source": "new",
        }
        release.save(self.state / "trial.json", self.trial)
        self.paired = {
            "pairs": 48,
            "runs": 2,
            "eligible": True,
            "reasons": [],
            "gained": 8,
            "lost": 1,
            "excluded": {},
        }
        self.live = {"uploads": self.uploads, "eligible": True, "reasons": []}
        for name, ret in [
            ("release.gameplay", "other"),
            ("promotion.evaluate", self.paired),
            ("ladder_exposure.evaluate", self.live),
        ]:
            p = patch("rollout." + name, return_value=ret)
            p.start()
            self.addCleanup(p.stop)

    def advance(self):
        return rollout.advance(self.state, Path("."), "b" * 40)[0]

    def test_worker_finishes_without_waiting_for_timer(self):
        self.paired.update(gained=8, lost=1)
        rollout.after_batch(self.state)
        self.assertFalse(read(self.state / "trial.json")["active"])
        self.assertIn("48/48", read(self.state / "status.json")["message"])
        self.assertTrue(read(self.state / "decision.json")["eligible"])

    def test_partial_trial_reports_the_build_and_remaining_work(self):
        self.paired.update(
            pairs=20, gained=4, lost=2, eligible=False, reasons=["need games"]
        )
        release.save(
            self.state / "trial.json", dict(self.trial, sampling=rollout.COVERAGE)
        )
        choice, message = rollout.advance(self.state, Path("."), "b" * 40)
        self.assertEqual(choice, "hold")
        self.assertIn("20/48", message)
        self.assertIn("a" * 12, message)
        self.assertIn("4 improved and 2 worsened", message)
        self.assertIn("defense", message)
        rollout.after_batch(self.state)
        self.assertEqual(read(self.state / "status.json")["message"], message)

    def queue(self):
        self.trial["sampling"] = rollout.COVERAGE
        release.save(self.state / "trial.json", self.trial)
        self.paired.update(
            pairs=0, runs=0, gained=0, lost=0, eligible=False, reasons=["need games"]
        )

    def test_only_unstarted_gameplay_changes_refresh_the_queue(self):
        self.queue()
        with patch("rollout.freeze", return_value=Path("latest")) as freeze:
            for source in ("original", "new"):
                with patch("rollout.release.gameplay", return_value=source):
                    self.assertEqual(self.advance(), "hold")
            freeze.assert_not_called()
            self.assertEqual(self.advance(), "hold")
            trial = read(self.state / "trial.json")
            self.assertEqual(trial["candidate"], "latest")
            self.assertEqual(trial["baseline"], "old")
            self.assertEqual(trial["head"], "b" * 40)
            self.assertEqual(read(self.state / "decision.json")["trial"], trial)
            self.assertEqual(self.advance(), "hold")
            freeze.assert_called_once()

    def test_in_flight_or_failed_job_pins_both_builds_without_a_valid_pair(self):
        self.queue()
        root = self.state / "trials"
        job = root / "runs/1-screen/job.json"
        release.save(job, self.trial)
        with patch("rollout.freeze") as freeze:
            self.assertEqual(self.advance(), "hold")
            job.unlink()
            event = dict(self.trial, event="failed")
            (root / "events.jsonl").write_text(json.dumps(event) + "\n")
            self.assertEqual(self.advance(), "hold")
            freeze.assert_not_called()
        self.assertEqual(read(self.state / "trial.json"), self.trial)

    def test_excluded_or_unscored_runs_and_legacy_policy_pin_the_build(self):
        with patch("rollout.freeze") as freeze:
            for fields in ({"runs": 1}, {"excluded": {"invalid_pairs": 1}}, {}):
                self.queue()
                self.paired.update(excluded={})
                self.paired.update(fields)
                if not fields:
                    self.trial["sampling"] = "coverage-v1"
                    release.save(self.state / "trial.json", self.trial)
                self.assertEqual(self.advance(), "hold")
            freeze.assert_not_called()

    def test_revert_to_attempted_snapshot_keeps_the_queue(self):
        self.queue()
        release.save(
            self.state / "trials/runs/1-screen/job.json",
            dict(self.trial, candidate="attempted"),
        )
        with patch("rollout.freeze", return_value=Path("attempted")):
            self.assertEqual(self.advance(), "hold")
        self.assertEqual(read(self.state / "trial.json"), self.trial)

    def test_remaining_drill_time_is_a_minimum(self):
        status = {
            "drills_first": True,
            "drill_floor_seconds": 86400,
            "practice_seconds": 82799,
        }
        release.save(self.state.parent / "status.json", status)
        self.assertIn("1h 1m", rollout.practice_remaining(self.state))
        status.update(practice_seconds=86401)
        release.save(self.state.parent / "status.json", status)
        self.assertEqual(rollout.practice_remaining(self.state), "")

    def test_holds_one_change_while_main_moves(self):
        self.paired.update(pairs=16, eligible=False, reasons=["need games"])
        self.assertEqual(self.advance(), "hold")
        self.assertEqual(read(self.state / "trial.json"), self.trial)
        self.paired.update(pairs=48, eligible=True, reasons=[])
        self.live.update(eligible=False, reasons=["too few starts"])
        self.assertEqual(self.advance(), "hold")
        self.assertFalse(read(self.state / "trial.json")["active"])
        self.live.update(eligible=True, reasons=[])
        self.assertEqual(self.advance(), "a" * 40)

    def test_new_trial_opts_into_coverage_before_collecting_games(self):
        (self.state / "trial.json").unlink()
        self.paired.update(pairs=0, eligible=False, reasons=["need games"])
        with patch("rollout.freeze", return_value=Path("next")):
            self.assertEqual(self.advance(), "hold")
        trial = read(self.state / "trial.json")
        self.assertEqual(trial["sampling"], "coverage-v2")
        self.assertEqual(trial["candidate"], "next")
        self.assertEqual(self.advance(), "hold")
        self.assertEqual(read(self.state / "trial.json"), trial)

    def test_no_retry_of_failed_candidate(self):
        self.paired.update(eligible=False, reasons=["no gain"])
        self.assertEqual(self.advance(), "hold")
        with patch("rollout.release.gameplay", return_value="new"):
            self.assertEqual(self.advance(), "hold")
        self.assertFalse(read(self.state / "trial.json")["qualified"])

    def test_impossible_finish_retires_candidate_without_a_release(self):
        self.paired.update(
            pairs=46,
            gained=5,
            lost=4,
            eligible=False,
            reasons=["need games"],
            excluded={"invalid_pairs": 8},
        )
        rollout.after_batch(self.state)
        report = read(self.state / "decision.json")
        self.assertAlmostEqual(report["best_case_p_value"], 562 / 2048)
        self.assertFalse(report["eligible"])
        self.assertFalse(report["trial"]["active"])
        self.assertFalse(report["trial"]["qualified"])
        self.assertIn("cannot pass", read(self.state / "status.json")["message"])
        with patch("rollout.release.gameplay", return_value="new"):
            self.assertEqual(self.advance(), "hold")
        self.paired.update(pairs=0, gained=0, lost=0)
        with patch("rollout.freeze", return_value=Path("next")):
            self.assertEqual(self.advance(), "hold")
        self.assertEqual(read(self.state / "trial.json")["candidate"], "next")

    def test_timer_can_reject_but_never_qualify_early(self):
        self.paired.update(
            pairs=47, gained=4, lost=0, eligible=False, reasons=["need games"]
        )
        self.assertEqual(self.advance(), "hold")
        self.assertEqual(read(self.state / "trial.json"), self.trial)
        self.paired.update(gained=8)
        self.assertEqual(self.advance(), "hold")
        self.assertEqual(read(self.state / "trial.json"), self.trial)
        self.paired.update(gained=3, excluded={"unreadable_or_mismatched": 1})
        self.assertEqual(self.advance(), "hold")
        self.assertEqual(read(self.state / "trial.json"), self.trial)
        self.paired.update(excluded={})
        self.assertEqual(self.advance(), "hold")
        self.assertFalse(read(self.state / "trial.json")["active"])
        self.assertFalse(read(self.state / "trial.json")["qualified"])

    def test_out_of_band_release_holds(self):
        self.live["uploads"]["Mothman-PC"] = "2026-12-17T22:00:00Z"
        self.assertEqual(self.advance(), "hold")

    def test_only_v2_changes(self):
        hashes = {name: f"{i:032x}" for i, name in enumerate(sorted(release.NAMES))}
        uploaded = {b: "f" * 32 for b in rollout.TRIAL_NAMES}
        release.save(
            self.state / "pending.json",
            {"head": "b", "scope": "v2", "prior_md5": hashes, "source": "new"},
        )
        summary = {
            "competition_id": 38,
            "bots": [
                {
                    "name": b,
                    "id": i,
                    "bot_zip_updated": self.uploads[b],
                    "bot_zip_md5hash": md5,
                    "competition_participation": {
                        "bot": i,
                        "active": True,
                        "competition": 38,
                        "elo": 1400,
                    },
                }
                for i, (b, md5) in enumerate({**hashes, **uploaded}.items())
            ],
        }

        def respond(*args):
            release.save(Path(args[-1]) / "all_bots_summary.json", summary)

        with (
            patch("arena_release.check_head"),
            patch("arena_release.watch", side_effect=["1", "2"]),
            patch("arena_release.uploaded", return_value=uploaded) as verify,
            patch("arena_release.gh", side_effect=respond),
        ):
            release.verify(self.state, "b")
        verify.assert_called_once_with("1", rollout.TRIAL_NAMES)
        current = read(self.state / "reference.json")
        self.assertEqual(current["md5"], {**hashes, **uploaded})
        self.assertEqual(current["snapshot"], "old")

    def test_reference_only_follows_a_verified_challenger(self):
        from types import SimpleNamespace

        policy = SimpleNamespace(RECEIPT="proof.json", digests=lambda p: "hashes")
        release.save(
            self.state / "proof.json",
            {"candidate": "fixed", "build": "a" * 12, "sha256": "hashes"},
        )
        hashes = {name: f"{i:032x}" for i, name in enumerate(sorted(release.NAMES))}
        self.ref.update(challenger_source="new", md5=hashes, review=True)
        self.live["counts"] = dict.fromkeys(rollout.TRIAL_NAMES, 10)
        games = [
            {"bot": b, "at": "2026-12-17T21:01:00Z", "delta": 0}
            for b in rollout.TRIAL_NAMES
            for _ in range(10)
        ]

        def check():
            return rollout.review_challenger(
                self.state, self.state, "b" * 40, self.ref, policy
            )

        with (
            patch("ladder_exposure.replay_snapshot"),
            patch("performance.recent", return_value={"games": games}),
            patch("arena_release.watch", return_value="89") as watch,
            patch("arena_release.verify") as verify,
        ):
            native = self.state / "ladder" / "native"
            native.mkdir(parents=True)
            games[0]["delta"] = -1
            self.assertIn("lost rating", check()[1])
            watch.assert_not_called()
            self.assertEqual(read(self.state / "reference.json")["snapshot"], "old")
            self.ref["review"] = True
            games[0]["delta"] = 1
            self.assertIn("local Racket benchmark", check()[1])
            watch.assert_not_called()
            verify.assert_not_called()
            self.assertFalse((self.state / "pending.json").exists())
            current = read(self.state / "reference.json")
            self.assertEqual(current["snapshot"], "fixed")
            self.assertEqual(current["source"], "new")
            self.assertFalse(current["review"])
            self.assertEqual(current["md5"], hashes)
            self.assertEqual(current["uploads"], self.uploads)
            native.rmdir()

            self.ref.update(snapshot="old", source="original", review=True)
            self.assertIn("Promoted", check()[1])
            self.assertEqual(watch.call_args.kwargs["bots"], "v1")
            verify.assert_called_once_with(self.state, "b" * 40)
            self.assertEqual(read(self.state / "pending.json")["scope"], "v1")
