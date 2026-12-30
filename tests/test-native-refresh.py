import hashlib
import json
import os
import runpy
import subprocess
import sys
import tempfile
import textwrap
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from crates.mothman.tools import native_archive
from tools import native_refresh as refresh
from tools import native_register as register


def _build_fake_rust_zip(
    path, name, binary_bytes, *, ladder_bot_id=None, legacy_rush=False
):
    race, config, policy, cheese_mode, _ = register.expected_archive_spec(
        name, legacy_rush=legacy_rush
    )
    config_data = native_archive.json_bytes(config)
    manifest = {
        "format_version": 1,
        "scope": "Local loopback guest prototype",
        "strategy": "test",
        "name": name,
        "race": race,
        "matchplay_sha256": native_archive.digest(binary_bytes),
        "profile_archive_sha256": "0" * 64,
        "profile_archive_config": {"BotName": name, "BotRace": race},
        "fairplay_source_sha256": "1" * 64,
        "fairplay_profile": "pro",
        "caps": {"apm": 540.0, "epm": 260.0, "burst_apm": 900.0},
        "policy": policy,
    }
    if cheese_mode:
        manifest["cheese_mode"] = True
        manifest["cheese_profile"] = config["CheeseProfile"]
    if ladder_bot_id is not None:
        manifest["ladder_bot_id"] = ladder_bot_id
    manifest_data = native_archive.json_bytes(manifest)
    launcher = native_archive.launcher(manifest, config_data, manifest_data)
    with zipfile.ZipFile(path, "w") as archive:
        native_archive.add_member(archive, name, launcher, 0o755)
        native_archive.add_member(archive, "matchplay", binary_bytes, 0o755)
        for member in native_archive.CONFIG_NAMES:
            native_archive.add_member(archive, member, config_data)
        native_archive.add_member(archive, "native_manifest.json", manifest_data)


def _build_fake_racket_zip(path, name):
    base = native_archive.base_profile_name(name)
    race = native_archive.RACES[base]
    rkt_path = "bots/" + ("Mothman-R" if base == "Mothman-X" else base) + ".rkt"
    cfg = native_archive.json_bytes(
        {"BotName": name, "BotRace": race, "BotPath": rkt_path}
    )
    with zipfile.ZipFile(path, "w") as archive:
        native_archive.add_member(archive, name, b"#!/bin/sh\necho DRY_RUN_OK\n", 0o755)
        native_archive.add_member(archive, rkt_path, b"#lang racket/base\n")
        for member in native_archive.CONFIG_NAMES:
            native_archive.add_member(archive, member, cfg)


def _build_plan_folder(root, *, migrate_w13=False):
    sys.path.insert(0, str(refresh.ROOT / "tools/eval-loop"))
    from rust_lane import STARTS

    source = "a1b2c3d4e5f6" + "0" * 28
    folder = root / ("w13-cutover-plan" if migrate_w13 else "rust16-plan")
    (folder / "previous").mkdir(parents=True)
    (folder / "candidate").mkdir(parents=True)
    old_bin = b"#!/bin/sh\n# old-binary-bytes\n"
    new_bin = b"#!/bin/sh\n# new-binary-bytes\n"
    previous_pins = {}
    candidate_pins = {}
    for name, bot_id in refresh.SLOTS.items():
        prev_zip = folder / "previous" / f"{name}.zip"
        cand_zip = folder / "candidate" / f"{name}.zip"
        use_id = bot_id if name not in refresh.TIMING_ATTACK else None
        _build_fake_rust_zip(cand_zip, name, new_bin, ladder_bot_id=use_id)
        if migrate_w13 and name in refresh.MIGRATABLE_RACKET_SLOTS:
            _build_fake_racket_zip(prev_zip, name)
        elif migrate_w13 and name in refresh.TIMING_ATTACK:
            _build_fake_rust_zip(
                prev_zip, name, old_bin, ladder_bot_id=None, legacy_rush=True
            )
        else:
            _build_fake_rust_zip(prev_zip, name, old_bin, ladder_bot_id=use_id)
        previous_pins[name] = refresh.fingerprint(prev_zip)
        candidate_pins[name] = refresh.fingerprint(cand_zip)
    plan = {"source": source, "previous": previous_pins, "candidate": candidate_pins}
    plan_path = folder / "plan.json"
    plan_path.write_text(json.dumps(plan, sort_keys=True, indent=2) + "\n")
    plan_sha = refresh.fingerprint(plan_path)["sha256"]
    profiles = {}
    for name in sorted(refresh.RUST):
        migrated_racket = migrate_w13 and name in refresh.MIGRATABLE_RACKET_SLOTS
        migrated_rush = migrate_w13 and name in refresh.TIMING_ATTACK
        pairs = []
        for level, opponent, seed in STARTS:
            cand_rec = {
                "archive_sha256": candidate_pins[name]["sha256"],
                "replay_sha256": hashlib.sha256(
                    f"cand-rep-{name}-{seed}".encode()
                ).hexdigest(),
                "game_sha256": hashlib.sha256(
                    f"cand-game-{name}-{seed}".encode()
                ).hexdigest(),
                "end_tick": 8064,
                "result": "Limit",
            }
            if migrated_racket:
                prev_rec = {
                    "archive_sha256": previous_pins[name]["sha256"],
                    "migrated_from_racket": True,
                }
                apm_prev = None
            elif migrated_rush:
                prev_rec = {
                    "archive_sha256": previous_pins[name]["sha256"],
                    "migrated_from_profile": native_archive.RUSH_PROFILE,
                }
                apm_prev = None
            else:
                prev_rec = {
                    "archive_sha256": previous_pins[name]["sha256"],
                    "replay_sha256": hashlib.sha256(
                        f"prev-rep-{name}-{seed}".encode()
                    ).hexdigest(),
                    "game_sha256": hashlib.sha256(
                        f"prev-game-{name}-{seed}".encode()
                    ).hexdigest(),
                    "end_tick": 8064,
                    "result": "Limit",
                }
                apm_prev = 180.0
            pairs.append(
                {
                    "map": level,
                    "opponent": opponent,
                    "seed": seed,
                    "comparison_tick": 8064,
                    "first_changed_order": None,
                    "previous": prev_rec,
                    "candidate": cand_rec,
                    "metrics": {
                        "accepted_unit_orders_per_minute": {
                            "previous": apm_prev,
                            "candidate": 195.0,
                            "delta": None if apm_prev is None else 15.0,
                        }
                    },
                }
            )
        profiles[name] = {"pairs": pairs}
    openings = {
        "source": source,
        "plan_sha256": plan_sha,
        "profiles": profiles,
        "pair_count": len(STARTS) * len(refresh.RUST),
        "changed_order_pairs": 0,
    }
    (folder / "openings.json").write_text(
        json.dumps(openings, sort_keys=True, indent=2) + "\n"
    )
    return folder, plan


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
                bot = row[f"bot{side}"]
                row[key] = {
                    "mode": "join",
                    "player_id": side,
                    "end_tick": 8064,
                    "result": "Limit",
                    "rush_goal": bot in refresh.CHEESE,
                    "macro_greed": bot in refresh.MACRO_GREED,
                    "timing_attack": bot in refresh.TIMING_ATTACK,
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

    def test_all_16_bots_both_seats_and_playstyle_telemetry(self):
        first = self.rows[0]
        first["raw_result"] = "Player2Win"
        first["our_telemetry"]["result"] = "Defeat"
        first["opp_telemetry"]["result"] = "Victory"
        refresh.check_matches(self.results, self.pins)
        self.assertEqual(self.review.call_count, 16)
        for seat in ("bot1", "bot2"):
            self.assertCountEqual([row[seat] for row in self.rows], refresh.RUST.keys())
        for row in self.rows:
            self.assertEqual(
                native_archive.base_profile_name(row["bot1"]),
                native_archive.base_profile_name(row["bot2"]),
            )
            self.assertNotEqual(row["bot1"], row["bot2"])

    def test_missing_mismatched_or_wrong_playstyle_telemetry(self):
        std_timing_row = self.rows[0]
        v2_cheese_row = next(r for r in self.rows if r["bot1"] == "Mothman-Z2")
        for record, change in (
            (self.results, {"archive_sha256": {}}),
            (self.results, {"matches": self.rows[:-1]}),
            (self.results, {"matches": self.rows + [std_timing_row]}),
            (std_timing_row, {"bot2": "Mothman-Z2"}),
            (std_timing_row, {"random_seed": 42}),
            (std_timing_row, {"opp_telemetry": None}),
            (std_timing_row, {"our_telemetry": None}),
            (std_timing_row["opp_telemetry"], {"player_id": 1}),
            (std_timing_row["opp_telemetry"], {"result": "Victory"}),
            (std_timing_row["opp_telemetry"], {"end_tick": 8060}),
            (std_timing_row["opp_telemetry"], {"timing_attack": False}),
            (std_timing_row["opp_telemetry"], {"rush_goal": True}),
            (std_timing_row["opp_telemetry"]["stats"], {"rejected": 1}),
            (v2_cheese_row["our_telemetry"], {"macro_greed": False}),
            (v2_cheese_row["opp_telemetry"], {"rush_goal": False}),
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
        self.folder, self.plan = _build_plan_folder(self.root, migrate_w13=False)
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
        p1 = patch.object(
            native_archive, "load_caps", return_value=("pro", ("540", "260", "900"))
        )
        p2 = patch.object(
            native_archive, "load_binary", side_effect=lambda p: p.read_bytes()
        )
        p1.start()
        p2.start()
        self.addCleanup(p1.stop)
        self.addCleanup(p2.stop)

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

    def publish(self, action=None, upload=None, folder=None):
        refresh.publish(
            folder or self.folder, action or self.action, self.get, upload or self.upload
        )

    def test_missing_or_wrong_profile_evidence_cannot_trigger_an_upload(self):
        evidence = json.loads((self.folder / "openings.json").read_bytes())
        pair = evidence["profiles"]["Mothman-P"]["pairs"][0]
        for obj, change in (
            (evidence, {"plan_sha256": "0" * 64}),
            (evidence, {"profiles": {}}),
            (evidence["profiles"]["Mothman-TR"], {"pairs": []}),
            (evidence["profiles"]["Mothman-Z2"], {"pairs": []}),
            (pair, {"seed": pair["seed"] + 1}),
            (pair["candidate"], {"archive_sha256": "0" * 64}),
            (pair["candidate"], {"result": "Defeat"}),
            (pair["candidate"], {"rejections": {"41/1": 9}}),
            (pair["metrics"], {"workers": {"previous": 40, "candidate": 20, "delta": -20}}),
            (pair["previous"], {"replay_sha256": ""}),
        ):
            with (
                self.subTest(change=change),
                patch.dict(obj, change),
                self.assertRaises(ValueError),
            ):
                refresh.check_openings(self.folder, evidence)
        with patch.object(refresh, "check_openings", side_effect=ValueError("missing")):
            with self.assertRaisesRegex(ValueError, "missing"):
                self.publish()
            self.assertFalse(self.calls)
            self.publish(self.revert)
            self.assertFalse(self.calls)

    def test_resume_and_rollback_update_all_sixteen_rust_slots(self):
        def interrupted(number, path):
            self.upload(number, path)
            raise TimeoutError

        with self.assertRaises(TimeoutError):
            self.publish(upload=interrupted)
        self.publish()
        self.publish()
        self.assertCountEqual(self.calls, refresh.RUST.values())
        self.assertEqual(len(self.calls), 16)
        self.publish(self.revert)
        self.assertEqual(len(self.calls), 32)
        for name, bot in self.bots.items():
            self.assertEqual(bot["bot_zip_md5hash"], self.plan["previous"][name]["md5"])

    def test_partial_release_supports_all_four_playstyle_pools_and_restores(self):
        names = ("Mothman-Z2", "Mothman-ZC", "Mothman-PR", "Mothman-XR")
        ids = [refresh.RUST[name] for name in names]
        trial = self.action.replace("refresh-", "refresh-z2-zc-pr-xr-")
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

    def test_partial_release_rejects_bad_scopes_and_unselected_drift(self):
        trial = self.action.replace("refresh-", "refresh-pr-xr-")
        for bad in (
            trial[:-1],
            trial + "0",
            trial.replace("pr-", "xr-"),
            trial.replace("pr-", "zz-"),
            trial.replace("pr-", "2z-"),
        ):
            with self.assertRaises(ValueError):
                self.publish(bad)
        self.bots["Mothman-P"]["bot_zip_md5hash"] = self.plan["candidate"]["Mothman-P"][
            "md5"
        ]
        with self.assertRaisesRegex(ValueError, "Unknown live version"):
            self.publish(trial)
        self.assertFalse(self.calls)

    def test_preflight_refuses_unknown_versions_and_inactive_slots(self):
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
        bad_dir = self.root / "bad-plan"
        bad_dir.mkdir()
        (bad_dir / "plan.json").write_text(json.dumps(self.plan))
        with self.assertRaises(ValueError):
            refresh.publish(bad_dir, self.action, self.get, self.upload)
        self.assertFalse(self.calls)

    def test_complete_a_pilot_without_reuploading_its_bots(self):
        self.publish(self.action.replace("refresh-", "refresh-t-tr-z2-"))
        file = self.root / "reference.json"
        pilot = {
            "md5": {n: self.bots[n]["bot_zip_md5hash"] for n in refresh.ROSTER},
            "uploads": {n: self.bots[n]["bot_zip_updated"] for n in refresh.ROSTER},
        }
        file.write_text(json.dumps(pilot))
        self.publish()
        self.assertCountEqual(self.calls, refresh.RUST.values())
        ratings = self.readback()
        for name in ("Mothman-T", "Mothman-Z2"):
            account = next(b for b in ratings["bots"] if b["name"] == name)
            with (
                patch.dict(account, updated="unexpected"),
                self.assertRaises(ValueError),
            ):
                refresh.sync(self.folder, self.action, ratings, self.root)
        self.assertEqual(json.loads(file.read_bytes()), pilot)
        refresh.sync(self.folder, self.action, ratings, self.root)
        updated = json.loads(file.read_bytes())
        for n in refresh.ROSTER:
            self.assertEqual(updated["md5"][n], self.bots[n]["bot_zip_md5hash"])
            self.assertEqual(updated["uploads"][n], self.bots[n]["bot_zip_updated"])
        updated["md5"]["Mothman-P"] = "unrecognized"
        file.write_text(json.dumps(updated))
        with self.assertRaises(ValueError):
            refresh.sync(self.folder, self.action, ratings, self.root)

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
        refresh.sync(self.folder, self.action, ratings, self.root)
        updated = json.loads(file.read_bytes())
        self.assertEqual(updated["snapshot"], "fixed")
        self.assertEqual(updated["racket_sources"], reference["racket_sources"])
        self.assertEqual(updated["md5"].keys(), prior.keys())
        self.assertEqual(
            updated["md5"]["Mothman-Z2"], self.bots["Mothman-Z2"]["bot_zip_md5hash"]
        )
        ratings["bots"].pop()
        with self.assertRaises(ValueError):
            refresh.sync(self.folder, self.action, ratings, self.root)

    def test_one_time_w13_racket_and_rush_to_timing_migration_and_rollback(self):
        mig_folder, mig_plan = _build_plan_folder(self.root, migrate_w13=True)
        for name, bot in self.bots.items():
            bot["bot_zip_md5hash"] = mig_plan["previous"][name]["md5"]
            bot["bot_zip_updated"] = "initial"
        action = "refresh-" + mig_plan["source"][:12]
        revert = action.replace("refresh-", "restore-")
        refresh.release_inputs(mig_folder, action, smoke=True)
        self.publish(action, folder=mig_folder)
        self.assertCountEqual(self.calls, refresh.RUST.values())
        for name, bot in self.bots.items():
            self.assertEqual(
                bot["bot_zip_md5hash"], mig_plan["candidate"][name]["md5"]
            )
        # Rollback safely restores retired Racket (2/C), legacy Rush (R), and prior Standard (v1).
        self.publish(revert, folder=mig_folder)
        self.assertEqual(len(self.calls), 32)
        for name, bot in self.bots.items():
            self.assertEqual(
                bot["bot_zip_md5hash"], mig_plan["previous"][name]["md5"]
            )

        # Reject non-native previous archive on an already-Rust Timing/Standard slot.
        for forbidden in ("Mothman-P", "Mothman-ZR"):
            bad_folder = self.root / f"bad-{forbidden}"
            bad_plan_dir, bad_plan = _build_plan_folder(bad_folder, migrate_w13=True)
            bad_prev = bad_plan_dir / "previous" / f"{forbidden}.zip"
            _build_fake_racket_zip(bad_prev, forbidden)
            bad_plan["previous"][forbidden] = refresh.fingerprint(bad_prev)
            (bad_plan_dir / "plan.json").write_text(
                json.dumps(bad_plan, indent=2) + "\n"
            )
            with self.assertRaisesRegex(ValueError, "Non-native previous archive"):
                refresh.select(bad_plan_dir, action, smoke=True)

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
            patch.object(refresh, "DIRECTORY", self.folder),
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
