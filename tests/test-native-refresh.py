import json
import os
import runpy
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import native_refresh as refresh


class RustSmokeTest(unittest.TestCase):
    def setUp(self):
        path = str(refresh.ROOT / "tools/eval-loop")
        sys.path.insert(0, path)
        self.addCleanup(sys.path.remove, path)
        review = patch("native_round_robin.review_match")
        self.review = review.start()
        self.addCleanup(review.stop)
        self.pins = {name: name for name in refresh.RUST}
        self.rows = []
        for task in refresh.smoke_pairs():
            row = {
                "bot1": task["bot"],
                "bot2": task["opponent"],
                "map": task["map"],
                "random_seed": task["random_seed"],
                "raw_result": "Tie",
                "game_steps": 8064,
                "exit_code": 0,
                "timed_out": False,
            }
            for side, key in enumerate(("our_telemetry", "opp_telemetry"), 1):
                row[key] = {
                    "mode": "join",
                    "player_id": side,
                    "end_tick": 8064,
                    "result": "Limit",
                    "rush_goal": row[f"bot{side}"] in refresh.RUSH,
                    "stats": {"charged_events": 42, "rejected": 0, "delayed_errors": 0},
                }
            self.rows.append(row)
        self.results = {
            "archive_sha256": self.pins.copy(),
            "run_dir": ".",
            "mothman_mode": "zip",
            "max_game_time": 8064,
            "matches": self.rows,
        }

    def test_both_seats_and_decisive_telemetry(self):
        first = self.rows[0]
        first["raw_result"] = "Player2Win"
        first["our_telemetry"]["result"] = "Defeat"
        first["opp_telemetry"]["result"] = "Victory"
        refresh.check_matches(self.results, self.pins)
        self.assertEqual(self.review.call_count, 8)
        for seat in ("bot1", "bot2"):
            self.assertCountEqual([row[seat] for row in self.rows], refresh.RUST.keys())
        for row in self.rows:
            self.assertEqual(
                row["bot1"].removesuffix("R"), row["bot2"].removesuffix("R")
            )
            self.assertNotEqual(row["bot1"], row["bot2"])

    def test_missing_mismatched_or_incomplete_evidence(self):
        row = self.rows[0]
        for record, change in (
            (self.results, {"archive_sha256": {}}),
            (self.results, {"matches": self.rows[:-1]}),
            (self.results, {"matches": self.rows + [row]}),
            (row, {"bot2": "Mothman-Z2"}),
            (row, {"random_seed": 42}),
            (row, {"opp_telemetry": None}),
            (row, {"our_telemetry": None}),
            (row["opp_telemetry"], {"player_id": 1}),
            (row["opp_telemetry"], {"result": "Victory"}),
            (row["opp_telemetry"], {"end_tick": 8060}),
            (row["opp_telemetry"], {"rush_goal": False}),
            (row["opp_telemetry"]["stats"], {"rejected": 1}),
        ):
            with (
                self.subTest(change=change),
                patch.dict(record, change),
                self.assertRaises(ValueError),
            ):
                refresh.check_matches(self.results, self.pins)


class RefreshTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.plan = json.loads((refresh.DIRECTORY / "plan.json").read_bytes())
        self.action = "refresh-" + self.plan["source"][:12]
        self.revert = self.action.replace("refresh-", "restore-")
        self.bots = {
            n: {
                "id": i,
                "name": n,
                "type": "cpplinux",
                "user": 3871,
                "plays_race": {"label": n[8].replace("X", "R")},
                "bot_zip_updated": "initial",
                "bot_zip_md5hash": self.plan["previous"][n]["md5"],
            }
            for n, i in refresh.SLOTS.items()
        }
        self.inactive = set()
        self.calls = []

    def get(self, path):
        if path.startswith("bots/?"):
            rows = list(self.bots.values())
        else:
            bot = int(path.split("bot=")[1].split("&")[0])
            rows = [{"bot": bot, "competition": 38, "active": bot not in self.inactive}]
        return {"next": None, "count": len(rows), "results": rows}

    def upload(self, number, path):
        self.assertEqual(number, refresh.RUST[path.stem])
        self.calls.append(number)
        bot = self.bots[path.stem]
        bot["bot_zip_updated"] = str(len(self.calls))
        bot["bot_zip_md5hash"] = refresh.fingerprint(path)["md5"]

    def publish(self, action=None, upload=None):
        refresh.publish(
            refresh.DIRECTORY, action or self.action, self.get, upload or self.upload
        )

    def test_missing_or_wrong_profile_evidence_cannot_trigger_an_upload(self):
        evidence = json.loads((refresh.DIRECTORY / "openings.json").read_bytes())
        pair = evidence["profiles"]["Mothman-P"]["pairs"][0]
        for obj, change in (
            (evidence, {"plan_sha256": "0" * 64}),
            (evidence, {"profiles": {}}),
            (evidence["profiles"]["Mothman-TR"], {"pairs": []}),
            (pair, {"seed": pair["seed"] + 1}),
            (pair["candidate"], {"archive_sha256": "0" * 64}),
            (pair["previous"], {"replay_sha256": ""}),
        ):
            with (
                self.subTest(change=change),
                patch.dict(obj, change),
                self.assertRaises(ValueError),
            ):
                refresh.check_openings(refresh.DIRECTORY, evidence)
        with patch.object(refresh, "check_openings", side_effect=ValueError("missing")):
            with self.assertRaisesRegex(ValueError, "missing"):
                self.publish()
            self.assertFalse(self.calls)
            self.publish(self.revert)
            self.assertFalse(self.calls)

    def test_resume_and_rollback_only_update_the_eight_rust_slots(self):
        def interrupted(number, path):
            self.upload(number, path)
            raise TimeoutError

        with self.assertRaises(TimeoutError):
            self.publish(upload=interrupted)
        self.publish()
        self.publish()
        self.assertCountEqual(self.calls, refresh.RUST.values())
        self.publish(self.revert)
        self.assertEqual(len(self.calls), 16)
        for name, bot in self.bots.items():
            self.assertEqual(bot["bot_zip_md5hash"], self.plan["previous"][name]["md5"])

    def test_rush_release_resumes_and_restores_without_touching_standard_bots(self):
        names = ("Mothman-PR", "Mothman-XR")
        ids = [refresh.RUST[name] for name in names]
        trial = self.action.replace("refresh-", "refresh-pr-xr-")
        undo = trial.replace("refresh-", "restore-")
        with patch.object(refresh, "check_openings", side_effect=ValueError("missing")):
            with self.assertRaisesRegex(ValueError, "missing"):
                self.publish(trial)
            self.assertFalse(self.calls)
        self.publish(trial)
        self.publish(trial)
        self.assertCountEqual(self.calls, ids)
        for name, bot in self.bots.items():
            if name not in names:
                self.assertEqual(bot["bot_zip_updated"], "initial")
        self.publish(undo)
        self.assertCountEqual(self.calls, ids * 2)
        for name, bot in self.bots.items():
            self.assertEqual(bot["bot_zip_md5hash"], self.plan["previous"][name]["md5"])

    def test_rush_release_rejects_changed_standard_packages_and_bad_scopes(self):
        trial = self.action.replace("refresh-", "refresh-pr-xr-")
        for bad in (
            trial[:-1],
            trial + "0",
            trial.replace("pr-", "xr-"),
            trial.replace("pr-", "pc-"),
            trial.replace("pr-", "p2-"),
        ):
            with self.assertRaises(ValueError):
                self.publish(bad)
        self.bots["Mothman-P"]["bot_zip_md5hash"] = self.plan["candidate"]["Mothman-P"][
            "md5"
        ]
        with self.assertRaisesRegex(ValueError, "Unknown live version"):
            self.publish(trial)
        self.assertFalse(self.calls)

    def test_preflight_refuses_unknown_versions_and_inactive_rush(self):
        self.inactive.add(1605)
        with self.assertRaises(ValueError):
            self.publish()
        self.inactive.clear()
        self.bots["Mothman-ZC"]["bot_zip_md5hash"] = "0" * 32
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse(self.calls)

    def test_drift_after_upload_prevents_second_write(self):
        def drift(number, path):
            self.upload(number, path)
            self.bots["Mothman-P2"]["bot_zip_updated"] = "changed"

        with self.assertRaisesRegex(ValueError, "Roster mismatch"):
            self.publish(upload=drift)
        self.assertEqual(len(self.calls), 1)

    def test_bad_revision_or_missing_rollback_stops_before_upload(self):
        with self.assertRaises(ValueError):
            self.publish("refresh-stale")
        (self.root / "plan.json").write_text(json.dumps(self.plan))
        with self.assertRaises(ValueError):
            refresh.publish(self.root, self.action, self.get, self.upload)
        self.assertFalse(self.calls)

    def test_complete_a_pilot_without_reuploading_its_bots(self):
        self.publish(self.action.replace("refresh-", "refresh-t-tr-z-"))
        file = self.root / "reference.json"
        pilot = {
            "md5": {n: self.bots[n]["bot_zip_md5hash"] for n in refresh.ROSTER},
            "uploads": {n: self.bots[n]["bot_zip_updated"] for n in refresh.ROSTER},
        }
        file.write_text(json.dumps(pilot))
        self.publish()
        self.assertCountEqual(self.calls, refresh.RUST.values())
        ratings = self.readback()
        for name in ("Mothman-T", "Mothman-X2"):
            account = next(b for b in ratings["bots"] if b["name"] == name)
            with (
                patch.dict(account, updated="unexpected"),
                self.assertRaises(ValueError),
            ):
                refresh.sync(refresh.DIRECTORY, self.action, ratings, self.root)
        self.assertEqual(json.loads(file.read_bytes()), pilot)
        refresh.sync(refresh.DIRECTORY, self.action, ratings, self.root)
        updated = json.loads(file.read_bytes())
        for n in refresh.ROSTER:
            self.assertEqual(updated["md5"][n], self.bots[n]["bot_zip_md5hash"])
            self.assertEqual(updated["uploads"][n], self.bots[n]["bot_zip_updated"])
        updated["md5"]["Mothman-P"] = "unrecognized"
        file.write_text(json.dumps(updated))
        with self.assertRaises(ValueError):
            refresh.sync(refresh.DIRECTORY, self.action, ratings, self.root)

    def test_sync_preserves_benchmark_and_racket_sources(self):
        prior = {n: self.bots[n]["bot_zip_md5hash"] for n in refresh.ROSTER}
        reference = {
            "md5": prior,
            "uploads": dict.fromkeys(prior, "initial"),
            "snapshot": "fixed",
            "racket_sources": {"Mothman-X": "racket"},
        }
        file = self.root / "reference.json"
        file.write_text(json.dumps(reference))
        self.publish()
        ratings = self.readback()
        refresh.sync(refresh.DIRECTORY, self.action, ratings, self.root)
        updated = json.loads(file.read_bytes())
        self.assertEqual(updated["snapshot"], "fixed")
        self.assertEqual(updated["racket_sources"], reference["racket_sources"])
        self.assertEqual(updated["md5"].keys(), prior.keys())
        self.assertEqual(
            updated["md5"]["Mothman-Z"], self.bots["Mothman-Z"]["bot_zip_md5hash"]
        )
        ratings["bots"].pop()
        with self.assertRaises(ValueError):
            refresh.sync(refresh.DIRECTORY, self.action, ratings, self.root)

    def readback(self):
        return {
            "competition_id": 38,
            "bots": [
                {
                    "name": n,
                    "id": b["id"],
                    "md5": b["bot_zip_md5hash"],
                    "updated": b["bot_zip_updated"],
                    "active": True,
                }
                for n, b in self.bots.items()
            ],
        }

    def test_dispatch_never_requests_games_or_modifies_bot_data(self):
        workflow = refresh.ROOT / ".github/workflows/deploy-aiarena.yml"
        script = self.root / "workflow.py"
        script.write_text(
            textwrap.dedent(
                workflow.read_text()
                .split("python3 - <<'PY'\n", 1)[1]
                .rsplit("\n          PY", 1)[0]
            )
        )

        def curl(command, **kwargs):
            endpoint = command[-1].split("/api/")[1]
            if "PATCH" in command:
                self.assertNotIn("bot_data_enabled=true", command)
                number = int(endpoint.split("/")[1])
                path = Path(next(s[9:] for s in command if s.startswith("bot_zip=@")))
                self.upload(number, path)
                return subprocess.CompletedProcess(command, 28, "000")
            return subprocess.CompletedProcess(
                command, 0, json.dumps(self.get(endpoint)) + "\n200"
            )

        with (
            patch.dict(
                os.environ,
                EVENT_NAME="workflow_dispatch",
                GITHUB_REF="refs/heads/main",
                NATIVE_ACTION=self.action,
                AIARENA_API_TOKEN="fixture",
            ),
            patch("subprocess.run", side_effect=curl),
            self.assertRaises(SystemExit) as exited,
        ):
            runpy.run_path(str(script), run_name="__main__")
        self.assertEqual(exited.exception.code, 0)
        self.assertCountEqual(self.calls, refresh.RUST.values())


if __name__ == "__main__":
    unittest.main()
