import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import native_archive
import stage_native_rollout
import stage_native_v1


class NativeRolloutStagingTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="mothman-stage-rollout-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        controls = self.root / "controls"
        controls.mkdir()
        self.slots = self.root / "slots"
        self.output = self.root / "plan"
        self.ratings = self.root / "ratings.json"
        self.manifest = self.slots / "manifest.json"
        self.name = "Mothman-X"
        self.bot_id = 1461
        self.baseline = controls / f"{self.name}.zip"
        binary = self.root / "matchplay"
        binary.write_bytes(b"#!/bin/sh\nexit 41\n")
        for name, race in native_archive.RACES.items():
            entry = "Mothman-R" if race == "Random" else name
            bot_path = f"bots/{entry}.rkt"
            config = {"BotName": name, "BotRace": race, "BotPath": bot_path}
            with zipfile.ZipFile(controls / f"{name}.zip", "w") as archive:
                for member in native_archive.CONFIG_NAMES:
                    archive.writestr(member, json.dumps(config))
                archive.writestr(name, b"Racket launcher")
                archive.writestr(bot_path, b"Racket source")
        with (
            patch.object(native_archive, "LADDER_SOURCE", controls),
            patch.object(native_archive, "load_binary", side_effect=Path.read_bytes),
            patch.object(
                native_archive, "load_caps", return_value=("pro", ("540", "260", "900"))
            ),
        ):
            stage_native_v1.stage(binary, self.slots)
        bot_ids = native_archive.LADDER_NAMES | {
            1518: "Mothman-ZC",
            1519: "Mothman-TC",
            1520: "Mothman-PC",
            1521: "Mothman-XC",
        }
        self.snapshot = {
            "competition_id": 38,
            "run_id": 123,
            "at": "2026-12-23T16:00:00Z",
            "bots": [
                {
                    "id": bot_id,
                    "name": name,
                    "active": True,
                    "updated": "2026-12-20T16:00:00Z",
                    "md5": (
                        stage_native_rollout.pin(controls / f"{name}.zip")["md5"]
                        if name in native_archive.RACES
                        else f"{bot_id:032x}"
                    ),
                }
                for bot_id, name in bot_ids.items()
            ],
        }
        self.write_ratings()

    def write_ratings(self):
        self.ratings.write_text(json.dumps(self.snapshot))

    def stage(self, *, baseline=None, bot_id=None):
        return stage_native_rollout.stage(
            self.slots,
            self.bot_id if bot_id is None else bot_id,
            self.baseline if baseline is None else baseline,
            self.ratings,
            self.output,
        )

    def cli(self, *args):
        result = subprocess.run(
            [sys.executable, "-B", stage_native_rollout.__file__, *args],
            check=True,
            capture_output=True,
            text=True,
            timeout=10,
        )
        return result.stdout.strip()

    def test_refresh_keeps_rollback_and_rejects_an_unknown_selected_bot(self):
        plan = self.stage()
        initial = json.loads(plan.read_text())
        target = next(b for b in self.snapshot["bots"] if b["name"] == self.name)
        other = next(b for b in self.snapshot["bots"] if b["name"] == "Mothman-P2")
        target["md5"] = initial["native"]["md5"]
        other["md5"] = "c" * 32
        self.write_ratings()
        self.cli("refresh", self.output, self.ratings)
        revised = json.loads(plan.read_text())
        self.assertEqual(revised["before"][self.name], initial["rollback"]["md5"])
        self.assertEqual(revised["before"]["Mothman-P2"], other["md5"])
        self.cli("check", self.output, self.ratings, "--rollback")
        target["md5"] = "f" * 32
        self.write_ratings()
        with self.assertRaisesRegex(ValueError, "either pinned"):
            stage_native_rollout.refresh(self.output, self.ratings)
        self.assertEqual(json.loads(plan.read_text()), revised)

    def test_cli_stages_and_checks_only_the_exact_slot_then_rolls_back(self):
        plan_path = self.output / "plan.json"
        self.assertEqual(
            self.cli(
                "stage",
                self.slots,
                str(self.bot_id),
                self.baseline,
                self.ratings,
                self.output,
            ),
            str(plan_path),
        )
        plan = json.loads(plan_path.read_bytes())
        self.assertEqual((plan["bot_id"], plan["name"]), (self.bot_id, self.name))
        self.assertEqual(plan["ratings_run"], self.snapshot["run_id"])
        self.assertEqual(
            {
                path.relative_to(self.output).as_posix()
                for path in self.output.rglob("*.zip")
            },
            {f"native/{self.name}.zip", f"rollback/{self.name}.zip"},
        )
        before = stage_native_rollout.roster(self.snapshot)
        post = before | {self.name: plan["native"]["md5"]}
        selected = json.loads(self.cli("check", self.output, self.ratings))
        self.assertEqual(selected["bot_id"], self.bot_id)
        self.assertEqual(
            selected["archive"], str(self.output / "native" / f"{self.name}.zip")
        )
        self.assertEqual(selected["expected"], post)

        for entry in self.snapshot["bots"]:
            entry["md5"] = post[entry["name"]]
        self.write_ratings()
        selected = json.loads(
            self.cli("check", self.output, self.ratings, "--rollback")
        )
        self.assertEqual(
            selected["archive"], str(self.output / "rollback" / f"{self.name}.zip")
        )
        self.assertEqual(selected["expected"], before)

    def test_rejects_wrong_rollback_source_even_if_it_is_a_valid_botzip(self):
        wrong_slot = self.baseline.parent / "Mothman-T.zip"
        with self.assertRaisesRegex(ValueError, "rollback archive"):
            self.stage(baseline=wrong_slot)
        with zipfile.ZipFile(self.baseline, "a") as archive:
            archive.writestr("new-build", b"not the running Racket revision")
        with self.assertRaisesRegex(ValueError, "baseline"):
            self.stage()
        self.assertFalse(self.output.exists())

    def test_rejects_incomplete_inactive_and_misidentified_rosters(self):
        original = list(self.snapshot["bots"])
        for bots, error in (
            (original[:-1], "Missing competition entries"),
            (
                [{**original[0], "active": False}, *original[1:]],
                "Unexpected competition",
            ),
            (
                [{**original[0], "id": original[1]["id"]}, *original[1:]],
                "Unexpected competition",
            ),
        ):
            with self.subTest(error=error):
                self.snapshot["bots"] = bots
                self.write_ratings()
                with self.assertRaisesRegex(ValueError, error):
                    self.stage()
                self.assertFalse(self.output.exists())

    def test_rejects_non_v1_id_and_preserves_existing_destination(self):
        with self.assertRaisesRegex(ValueError, "numeric v1 ID"):
            self.stage(bot_id=1508)
        self.output.mkdir()
        existing = self.output / "keep"
        existing.write_text("unchanged")
        with self.assertRaises(FileExistsError):
            self.stage()
        self.assertEqual(list(self.output.iterdir()), [existing])
        self.assertEqual(existing.read_text(), "unchanged")

    def test_rejects_receipt_archive_digest_and_metadata_mismatch(self):
        original = self.manifest.read_bytes()
        for field, value, error in (
            (
                "dry_run",
                {"status": "DRY_RUN_OK", "ladder_bot_id": 1460},
                "staging receipt",
            ),
            ("archive_sha256", "f" * 64, "staged package"),
        ):
            with self.subTest(field=field):
                document = json.loads(original)
                document["slots"][self.name][field] = value
                self.manifest.write_text(json.dumps(document))
                with self.assertRaisesRegex(ValueError, error):
                    self.stage()
                self.assertFalse(self.output.exists())

        document = json.loads(original)
        document["slots"][self.name]["manifest"]["race"] = "Terran"
        self.manifest.write_text(json.dumps(document))
        with self.assertRaisesRegex(ValueError, "tested executable"):
            self.stage()
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
