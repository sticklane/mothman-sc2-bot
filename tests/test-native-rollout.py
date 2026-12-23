import hashlib
import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from native_rollout import expected_hashes, verify_plan


class NativeRolloutTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.name = "Mothman-X"
        self.bot_id = 1461
        self.native = self.root / "native" / f"{self.name}.zip"
        self.rollback = self.root / "rollback" / f"{self.name}.zip"
        self.native.parent.mkdir()
        self.rollback.parent.mkdir()
        self.write_archive(self.rollback, native=False)
        self.write_archive(self.native, native=True)
        self.before = {
            f"Mothman-{race}{suffix}": f"{i:032x}"
            for i, (race, suffix) in enumerate(
                (r, s) for r in "ZTPX" for s in ("", "2", "C")
            )
        }
        self.before[self.name] = self.digests(self.rollback)["md5"]
        self.plan = {
            "format_version": 1,
            "bot_id": self.bot_id,
            "name": self.name,
            "before": self.before,
            "native": self.digests(self.native),
            "rollback": self.digests(self.rollback),
        }
        self.write_plan()

    def write_archive(self, path, *, native, config=None, manifest=None):
        bot_path = self.name if native else "bots/Mothman-R.rkt"
        archive_config = {
            "BotName": self.name,
            "BotRace": "Random",
            "BotPath": bot_path,
            **(config or {}),
        }
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr(self.name, "launcher")
            for key in ("config.json", "bot_config.json"):
                archive.writestr(key, json.dumps(archive_config))
            if native:
                archive.writestr("matchplay", "native matchplay")
                archive.writestr(
                    "native_manifest.json",
                    json.dumps(
                        {
                            "format_version": 1,
                            "name": self.name,
                            "race": "Random",
                            "ladder_bot_id": self.bot_id,
                            **(manifest or {}),
                        }
                    ),
                )
            else:
                archive.writestr(bot_path, "racket player")

    def write_plan(self):
        (self.root / "plan.json").write_text(json.dumps(self.plan))

    @staticmethod
    def digests(path):
        data = path.read_bytes()
        return {kind: hashlib.new(kind, data).hexdigest() for kind in ("sha256", "md5")}

    def test_rollout_and_rollback_change_only_one_slot(self):
        post = self.before | {self.name: self.plan["native"]["md5"]}
        self.assertEqual(expected_hashes(self.root), post)
        self.assertEqual(expected_hashes(self.root, rollback=True), self.before)
        self.assertEqual(
            verify_plan(self.root, self.before), (self.bot_id, self.name, self.native)
        )
        self.assertEqual(
            verify_plan(self.root, post, rollback=True),
            (self.bot_id, self.name, self.rollback),
        )
        with self.assertRaisesRegex(ValueError, self.name):
            verify_plan(self.root, post)
        with self.assertRaisesRegex(ValueError, self.name):
            verify_plan(self.root, self.before, rollback=True)

    def test_requires_complete_matching_live_roster(self):
        with self.assertRaisesRegex(ValueError, "all 12"):
            verify_plan(self.root, {self.name: self.before[self.name]})
        unrelated = "Mothman-P2"
        with self.assertRaisesRegex(ValueError, unrelated):
            verify_plan(self.root, self.before | {unrelated: "f" * 32})

    def test_exact_target_and_archive_pair(self):
        self.plan["bot_id"] = 1508
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "exact v1 bot ID"):
            verify_plan(self.root, self.before)
        self.plan["bot_id"] = 1458
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "name does not match"):
            verify_plan(self.root, self.before)
        self.plan["bot_id"] = self.bot_id
        self.write_plan()
        (self.native.parent / "Mothman-X2.zip").touch()
        with self.assertRaisesRegex(ValueError, "single native archive"):
            verify_plan(self.root, self.before)

    def test_rejects_changed_archive_and_incorrect_rollback_digest(self):
        self.plan["rollback"]["md5"] = "f" * 32
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "rollback archive MD5 mismatch"):
            expected_hashes(self.root)
        self.plan["rollback"] = self.digests(self.rollback)
        self.before[self.name] = "e" * 32
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "baseline"):
            verify_plan(self.root, self.before)
        self.native.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "native archive SHA256 mismatch"):
            verify_plan(self.root, self.before)

    def test_config_manifest_and_archive_role_must_match(self):
        for args, error in (
            ({"config": {"BotName": "Mothman-X2"}}, "config"),
            ({"manifest": {"ladder_bot_id": 1508}}, "manifest"),
            ({"manifest": {"race": "Terran"}}, "manifest"),
        ):
            with self.subTest(args=args):
                self.write_archive(self.native, native=True, **args)
                self.plan["native"] = self.digests(self.native)
                self.write_plan()
                with self.assertRaisesRegex(ValueError, error):
                    verify_plan(self.root, self.before)
        self.write_archive(self.native, native=True)
        self.write_archive(self.rollback, native=True)
        self.plan["native"] = self.digests(self.native)
        self.plan["rollback"] = self.digests(self.rollback)
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "Racket rollback"):
            verify_plan(self.root, self.before)


if __name__ == "__main__":
    unittest.main()
