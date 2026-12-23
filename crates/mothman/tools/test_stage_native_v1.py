import json
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import native_archive
import stage_native_v1


class NativeV1StagingTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="mothman-stage-v1-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.controls = self.root / "controls"
        self.controls.mkdir()
        self.destination = self.root / "staged"
        self.binary = self.root / "matchplay-source"
        self.binary.write_bytes(b"#!/bin/sh\nexit 41\n")
        self.binary.chmod(0o755)
        for name, race in native_archive.RACES.items():
            config = {"BotName": name, "BotRace": race, "BotPath": f"bots/{name}.rkt"}
            with zipfile.ZipFile(self.controls / f"{name}.zip", "w") as archive:
                for member in native_archive.CONFIG_NAMES:
                    archive.writestr(member, json.dumps(config))
                archive.writestr(name, b"control launcher")

    def test_stages_exact_v1_slots_and_keeps_their_controls(self):
        hashes = {
            path.name: stage_native_v1.sha256(path) for path in self.controls.iterdir()
        }
        with (
            patch.object(native_archive, "LADDER_SOURCE", self.controls),
            patch.object(native_archive, "load_binary", side_effect=Path.read_bytes),
            patch.object(
                native_archive, "load_caps", return_value=("pro", ("540", "260", "900"))
            ),
        ):
            result = stage_native_v1.stage(self.binary, self.destination)
            with self.assertRaises(FileExistsError):
                stage_native_v1.stage(self.binary, self.destination)

        document = json.loads(result.read_bytes())
        self.assertEqual(set(document["slots"]), set(native_archive.RACES))
        self.assertEqual(
            document["matchplay_sha256"], stage_native_v1.sha256(self.binary)
        )
        for bot_id, name in native_archive.LADDER_NAMES.items():
            if name not in native_archive.RACES:
                continue
            with self.subTest(name=name):
                slot = document["slots"][name]
                self.assertEqual(slot["manifest"]["ladder_bot_id"], bot_id)
                self.assertEqual(
                    slot["manifest"]["policy"], {"gas": True, "expand": True}
                )
                self.assertEqual(slot["control"]["sha256"], hashes[f"{name}.zip"])
                artifact = self.destination / slot["archive"]
                self.assertEqual(
                    slot["archive_sha256"], stage_native_v1.sha256(artifact)
                )
                launcher = self.destination / slot["launcher"]
                run = subprocess.run(
                    [launcher, "--dry-run"], check=True, capture_output=True, timeout=5
                )
                self.assertEqual(json.loads(run.stdout), slot["dry_run"])
        self.assertEqual(
            {
                path.name: stage_native_v1.sha256(path)
                for path in self.controls.iterdir()
            },
            hashes,
        )

    def test_verification_failure_does_not_publish_a_directory(self):
        with (
            patch.object(native_archive, "LADDER_SOURCE", self.controls),
            patch.object(native_archive, "load_binary", side_effect=Path.read_bytes),
            patch.object(
                native_archive, "load_caps", return_value=("pro", ("540", "260", "900"))
            ),
            patch.object(
                stage_native_v1,
                "verify_archive",
                side_effect=ValueError("bad manifest"),
            ),
            self.assertRaisesRegex(ValueError, "bad manifest"),
        ):
            stage_native_v1.stage(self.binary, self.destination)
        self.assertFalse(self.destination.exists())

    def test_rejects_output_inside_the_repository(self):
        with (
            patch.object(native_archive, "ROOT", self.root),
            self.assertRaisesRegex(ValueError, "outside the repository"),
        ):
            stage_native_v1.stage(self.binary, self.destination)
        self.assertFalse(self.destination.exists())


if __name__ == "__main__":
    unittest.main()
