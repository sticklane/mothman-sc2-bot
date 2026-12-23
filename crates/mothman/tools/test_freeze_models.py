import json
import shutil
import struct
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from freeze_models import MODELS, digest, freeze, verify

REVISION = "92a29f2dbdcf74d000f000df983c761d5875fd2a"


def output(name, part):
    header, count, _ = MODELS[name]
    return header + bytes(count * 8) if part == "weights" else b'[{"name":"test"}]'


class FreezeModels(unittest.TestCase):
    def test_freeze_records_revision_sources_and_portable_hashes(self):
        with (
            TemporaryDirectory() as temp,
            patch("freeze_models.export", side_effect=output),
        ):
            original = Path(temp) / "original"
            expected = freeze(original, REVISION)
            manifest = json.loads((original / "manifest.json").read_text())
            self.assertEqual(manifest["revision"], REVISION)
            self.assertEqual(manifest["schema"], 2)
            self.assertEqual(len(manifest["sources"]), 5)
            moved = Path(temp) / "moved"
            shutil.move(original, moved)
            self.assertEqual(verify(moved), expected)
            self.assertEqual(set(expected), {"neural", "owm", "potential"})
            (moved / "neural.json").write_bytes(b"[]")
            with self.assertRaisesRegex(ValueError, "SHA256 mismatch"):
                verify(moved)
            with self.assertRaises(FileExistsError):
                freeze(moved, REVISION)

    def test_broken_export_does_not_create_destination(self):
        for bad in (
            b"broken",
            b"MOTHGC01",
            output("neural", "weights")[:-8] + struct.pack("<d", float("nan")),
        ):
            with (
                self.subTest(length=len(bad)),
                TemporaryDirectory() as temp,
                patch("freeze_models.export", return_value=bad),
            ):
                folder = Path(temp) / "models"
                with self.assertRaises(ValueError):
                    freeze(folder, REVISION)
                self.assertFalse(folder.exists())

    def test_manifest_hash_cannot_hide_malformed_weights_or_missing_provenance(self):
        with (
            TemporaryDirectory() as temp,
            patch("freeze_models.export", side_effect=output),
        ):
            folder = Path(temp) / "models"
            freeze(folder, REVISION, fixtures=False)
            self.assertFalse((folder / "owm.json").exists())
            path = folder / "manifest.json"
            manifest = json.loads(path.read_text())
            bad = b"MOTHOW02" + output("owm", "weights")[8:]
            (folder / "owm.bin").write_bytes(bad)
            manifest["sha256"]["owm.bin"] = digest(bad)
            path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "header or size"):
                verify(folder)
            del manifest["revision"]
            path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "source revision"):
                verify(folder)

    def test_legacy_bundle_has_only_its_two_verified_models(self):
        for fixtures in (False, True):
            with (
                self.subTest(fixtures=fixtures),
                TemporaryDirectory() as temp,
                patch("freeze_models.export", side_effect=output),
            ):
                folder = Path(temp) / "models"
                freeze(folder, REVISION, fixtures=fixtures)
                path = folder / "manifest.json"
                manifest = json.loads(path.read_text())
                manifest["schema"] = 1
                del manifest["sources"]["crates/mothman/tools/export-potential.rkt"]
                del manifest["sha256"]["potential.bin"]
                if fixtures:
                    del manifest["sha256"]["potential.json"]
                    (folder / "potential.json").unlink()
                path.write_text(json.dumps(manifest))
                with self.assertRaisesRegex(ValueError, "unverified model file"):
                    verify(folder)
                (folder / "potential.bin").unlink()
                self.assertEqual(set(verify(folder)), {"neural", "owm"})

    def test_new_bundle_rejects_missing_or_malformed_potential(self):
        with (
            TemporaryDirectory() as temp,
            patch("freeze_models.export", side_effect=output),
        ):
            folder = Path(temp) / "models"
            freeze(folder, REVISION, fixtures=False)
            potential = folder / "potential.bin"
            potential.unlink()
            with self.assertRaises(FileNotFoundError):
                verify(folder)
            potential.write_bytes(output("potential", "weights")[:-8])
            with self.assertRaisesRegex(ValueError, "SHA256 mismatch for potential"):
                verify(folder)
            path = folder / "manifest.json"
            manifest = json.loads(path.read_text())
            manifest["sha256"]["potential.bin"] = digest(potential.read_bytes())
            path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "invalid potential weights"):
                verify(folder)
            del manifest["sha256"]["potential.bin"]
            path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "invalid model manifest files"):
                verify(folder)
