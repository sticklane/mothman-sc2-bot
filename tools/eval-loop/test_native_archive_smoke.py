import hashlib
import json
import stat
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from native_archive_smoke import extract_archive, smoke
from native_duel import run_duel


class NativeArchiveSmokeTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.archive = self.root / "Mothman-X.zip"
        self.host = self.root / "host"
        self.host.write_bytes(b"host")
        self.host.chmod(0o755)
        self.map_path = self.root / "Fixture.SC2Map"
        self.map_path.write_bytes(b"map")
        self.binary = b"frozen matchplay"
        self.manifest = {
            "format_version": 1,
            "race": "Random",
            "name": "Mothman-X",
            "matchplay_sha256": hashlib.sha256(self.binary).hexdigest(),
            "caps": {"apm": 541.5, "epm": 260, "burst_apm": 900},
        }

    def write_archive(self, *, unexpected=None, binary=None):
        config = {"BotName": "Mothman-X", "BotRace": "Random", "BotPath": "Mothman-X"}
        members = {
            "Mothman-X": b'#!/bin/sh\nexec ./matchplay "$@"\n',
            "matchplay": self.binary if binary is None else binary,
            "config.json": json.dumps(config).encode(),
            "bot_config.json": json.dumps(config).encode(),
            "native_manifest.json": json.dumps(self.manifest).encode(),
        }
        if unexpected:
            members[unexpected] = b"extra"
        with zipfile.ZipFile(self.archive, "w") as archive:
            for name, data in members.items():
                mode = 0o755 if name in ("Mothman-X", "matchplay") else 0o644
                info = zipfile.ZipInfo(name)
                info.external_attr = (stat.S_IFREG | mode) << 16
                archive.writestr(info, data)
        return hashlib.sha256(self.archive.read_bytes()).hexdigest()

    def test_rejects_outer_hash_member_injection_and_guest_payload_changes(self):
        expected = self.write_archive()
        with self.assertRaisesRegex(ValueError, "frozen digest"):
            extract_archive(self.archive, "0" * 64, self.root)
        self.assertEqual(
            expected, hashlib.sha256(self.archive.read_bytes()).hexdigest()
        )

        for unexpected in ("../outside", "/absolute"):
            digest = self.write_archive(unexpected=unexpected)
            with self.assertRaisesRegex(ValueError, "unexpected archive members"):
                extract_archive(self.archive, digest, self.root)
        digest = self.write_archive(binary=b"different binary")
        with self.assertRaisesRegex(ValueError, "archive manifest"):
            extract_archive(self.archive, digest, self.root)
        self.assertFalse((self.root / "matchplay").exists())

    def test_passes_read_only_archive_to_duel_and_records_both_players(self):
        digest = self.write_archive()

        def launch(command, **kwargs):
            self.assertIn("--pull=never", command)
            self.assertEqual(command[command.index("--network") + 1], "none")
            entrypoint = command.index("/bot-archive/Mothman-X")
            self.assertEqual(
                command[entrypoint + 1 : entrypoint + 4], ["", "1024", "--caps"]
            )
            mount = next(item for item in command if item.endswith(":/bot-archive:ro"))
            self.assertEqual(
                (Path(mount.split(":")[0]) / "matchplay").read_bytes(), self.binary
            )
            archive_line = next(
                line
                for line in command[command.index("-c") + 1].splitlines()
                if "--OpponentId local-smoke" in line
            )
            self.assertIn(
                "--GamePort 5002 --StartPort 5100 --LadderServer 127.0.0.1",
                archive_line,
            )
            self.assertIn('--loop-limit "$archive_loop_limit"', archive_line)
            self.assertNotIn("--race", archive_line)
            self.assertNotIn("--caps", archive_line)
            common = {
                "result": "Limit",
                "end_tick": 1024,
                "loop_limit": 1024,
                "gas": False,
                "expand": False,
                "cohesion": False,
                "stats": {},
                "checkpoints": [],
            }
            host = {
                **common,
                "caps": [540, 260, 900],
                "player_id": 1,
                "requested": "Terran",
                "race": "Terran",
                "mode": "host",
                "seed": 789,
            }
            guest = {
                **common,
                "caps": list(self.manifest["caps"].values()),
                "player_id": 2,
                "requested": "Random",
                "race": "Zerg",
                "mode": "join",
            }
            return subprocess.CompletedProcess(
                command, 0, stdout=f"{json.dumps(host)}\n{json.dumps(guest)}\n"
            )

        with patch("native_duel.subprocess.run", side_effect=launch) as execute:
            report = smoke(self.host, self.map_path, self.archive, digest)
        execute.assert_called_once()
        self.assertEqual(report["archive_sha256"], digest)
        self.assertEqual(
            report["guest"]["binary_sha256"], self.manifest["matchplay_sha256"]
        )
        self.assertEqual(report["guest"]["race"], "Zerg")
        self.assertEqual(
            report["host"]["opponent_binary_sha256"], report["guest"]["binary_sha256"]
        )
        self.assertFalse(list(self.root.glob(".native-smoke-*")))

    def test_rejects_archive_entry_with_ambiguous_binary_override(self):
        digest = self.write_archive()
        entry, _ = extract_archive(self.archive, digest, self.root)
        for name in ("config.json", "bot_config.json", "native_manifest.json"):
            self.assertEqual((entry.parent / name).stat().st_mode & 0o777, 0o644)
        with self.assertRaisesRegex(ValueError, "invalid archive guest settings"):
            run_duel(
                self.host,
                self.map_path,
                guest_binary=self.host,
                guest_archive_entry=entry,
                guest_archive_caps=(540, 260, 900),
            )


if __name__ == "__main__":
    unittest.main()
