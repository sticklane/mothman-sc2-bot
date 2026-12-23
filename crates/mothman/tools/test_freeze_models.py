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
            self.assertEqual(len(manifest["sources"]), 4)
            moved = Path(temp) / "moved"
            shutil.move(original, moved)
            self.assertEqual(verify(moved), expected)
            self.assertEqual(set(expected), {"neural", "owm"})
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
