import hashlib
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import native_register as register


class ArenaFixture:
    def __init__(self):
        self.bots = {
            name: {
                "name": name,
                "id": bot_id,
                "bot_zip_updated": "old",
                "bot_zip_md5hash": name,
            }
            for name, bot_id in register.ROSTER.items()
        }
        self.active = set(register.ROSTER.values())
        self.limit = 16
        self.owner = register.OWNER
        self.mutations = []
        self.lose_next_reply = False

    @staticmethod
    def page(rows):
        return {"results": rows, "count": len(rows), "next": None}

    def get(self, path):
        if path == "bots/?user=3871&limit=100":
            return self.page(list(self.bots.values()))
        if path.startswith("bots/?name="):
            name = path.split("=", 1)[1]
            return self.page([self.bots[name]] if name in self.bots else [])
        if path.startswith("competition-participations/?bot="):
            bot_id = int(path.split("=")[1].split("&")[0])
            return self.page(
                [{"bot": bot_id, "competition": 38, "active": True}]
                if bot_id in self.active
                else []
            )
        if path == "competitions/38/":
            return {"id": 38, "status": "open"}
        raise AssertionError(f"unexpected GET {path}")

    def graphql(self, query, variables=None, archive=None):
        if query == register.VIEWER:
            return {
                "viewer": {
                    "user": {"id": register.relay_id("UserType", self.owner)},
                    "activeBotParticipations": len(self.active),
                    "activeBotParticipationLimit": self.limit,
                }
            }
        self.mutations.append((query, variables))
        data = variables["input"]
        if query == register.UPLOAD:
            name = data["name"]
            assert name not in self.bots and data["botZip"] is None
            bot_id = 2000 + len(self.bots)
            self.bots[name] = {
                "id": bot_id,
                "name": name,
                "user": register.OWNER,
                "plays_race": {"label": data["playsRace"]},
                "type": data["type"],
                "bot_data_enabled": data["botDataEnabled"],
                "bot_zip_updated": "new",
                "bot_zip_md5hash": hashlib.md5(
                    archive, usedforsecurity=False
                ).hexdigest(),
            }
            if self.lose_next_reply:
                self.lose_next_reply = False
                raise register.ArenaError("connection closed after commit")
            return {
                "uploadBot": {
                    "bot": {"id": register.relay_id("BotType", bot_id)},
                    "errors": [],
                }
            }
        assert query == register.ACTIVATE
        assert data["competition"] == register.relay_id("CompetitionType", 38)
        assert data["active"] is True
        bot_id = next(
            bot["id"]
            for bot in self.bots.values()
            if data["bot"] == register.relay_id("BotType", bot["id"])
        )
        assert bot_id not in register.ROSTER.values()
        self.active.add(bot_id)
        return {"updateCompetitionParticipation": {"errors": []}}


class RegistrationTests(unittest.TestCase):
    def setUp(self):
        self.arena = ArenaFixture()
        self.archives = {name: name.encode() for name in register.RUSH_RACES}

    def test_register_and_verify_then_rerun_without_mutations(self):
        register.publish(self.arena, self.archives)
        self.assertEqual(len(self.arena.mutations), 8)
        self.assertEqual(len(self.arena.active), 16)
        self.arena.mutations.clear()
        register.publish(self.arena, self.archives)
        self.assertEqual(self.arena.mutations, [])

    def test_recovers_after_server_commits_upload_without_reply(self):
        self.arena.lose_next_reply = True
        register.publish(self.arena, self.archives)
        self.assertEqual(len(self.arena.mutations), 8)
        self.assertEqual(len(self.arena.active), 16)

    def test_checks_capacity_before_uploading(self):
        self.arena.limit = 15
        with self.assertRaisesRegex(register.ArenaError, "12/15"):
            register.publish(self.arena, self.archives)
        self.assertEqual(self.arena.mutations, [])

    def test_refuses_existing_mismatched_package_without_writes(self):
        name = "Mothman-XR"
        self.arena.bots[name] = {"id": 2000, "name": name, "user": 4000}
        with self.assertRaisesRegex(register.ArenaError, name):
            register.publish(self.arena, self.archives)
        self.assertEqual(self.arena.mutations, [])

    def test_refuses_wrong_viewer(self):
        self.arena.owner = 4000
        with self.assertRaisesRegex(register.ArenaError, "author #3871"):
            register.publish(self.arena, self.archives)
        self.assertEqual(self.arena.mutations, [])

    def test_upload_uses_graphql_multipart_file_path(self):
        arena = register.Arena("test token")
        with patch.object(arena, "request", return_value={"data": {}}) as request:
            arena.graphql(register.UPLOAD, {"input": {"botZip": None}}, b"zip bytes")
        path, body, content_type = request.call_args.args
        self.assertEqual(path, "graphql/")
        self.assertTrue(content_type.startswith("multipart/form-data; boundary="))
        self.assertIn(b'{"0":["variables.input.botZip"]}', body)
        self.assertIn(b"\r\n\r\nzip bytes\r\n", body)

    def test_check_verifies_launcher_embedded_zip_hashes(self):
        archiver = register.native_archive
        name = "Mothman-ZR"
        binary = b"fixture binary"
        caps = {"apm": 3.0, "epm": 2.0, "burst_apm": 4.0}
        config = archiver.json_bytes(
            {
                "BotName": name,
                "BotRace": "Zerg",
                "BotPath": name,
                "CheeseMode": True,
                "CheeseProfile": archiver.RUSH_PROFILE,
            }
        )
        manifest = {
            "format_version": 1,
            "name": name,
            "race": "Zerg",
            "cheese_mode": True,
            "cheese_profile": archiver.RUSH_PROFILE,
            "policy": register.RUSH_POLICY,
            "matchplay_sha256": archiver.digest(binary),
            "caps": caps,
            "fairplay_profile": "pro",
        }
        manifest_bytes = archiver.json_bytes(manifest)
        launcher = archiver.launcher(manifest, config, manifest_bytes)
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / f"{name}.zip"
            with zipfile.ZipFile(path, "w") as archive:
                archiver.add_member(archive, name, launcher, 0o755)
                archiver.add_member(archive, "matchplay", binary, 0o755)
                archiver.add_member(archive, "native_manifest.json", manifest_bytes)
                archiver.add_member(archive, "config.json", config)
                archiver.add_member(archive, "bot_config.json", config)
            with (
                patch.object(
                    archiver, "load_caps", return_value=("pro", ("3", "2", "4"))
                ),
                patch.object(
                    archiver, "load_binary", side_effect=lambda path: path.read_bytes()
                ),
            ):
                self.assertEqual(register.verify_archive(path, name), path.read_bytes())
                with self.assertRaisesRegex(ValueError, "Unexpected ZIP members"):
                    register.verify_archive(path, "Mothman-TR")


if __name__ == "__main__":
    unittest.main()
