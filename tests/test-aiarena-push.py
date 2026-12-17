"""Exercise deployment selection on an actual shallow multi-commit push."""

import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from contextlib import chdir
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import arena_policy as policy
from tools.aiarena_push import push_targets, saved_upload


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


class PushTests(unittest.TestCase):
    def test_upload_readback_requires_the_requested_state(self):
        current = {
            "id": 9,
            "bot_zip_updated": "2026-12-17T12:00:00Z",
            "bot_zip_md5hash": "c" * 32,
            "bot_data_enabled": True,
        }
        for value in (
            None,
            [],
            {},
            dict(current, id=8),
            dict(current, bot_zip_updated=None),
            dict(current, bot_data_enabled=False),
            dict(current, bot_zip_md5hash="a" * 32),
        ):
            self.assertIsNone(
                saved_upload(lambda path, value=value: value, 9, "c" * 32)
            )
        calls = []
        self.assertEqual(
            saved_upload(lambda path: calls.append(path) or current, 9, "c" * 32),
            current,
        )
        self.assertEqual(calls, ["bots/9/"])

    def test_shallow_push_ending_with_tools_keeps_earlier_packages(self):
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            git("init", "-q", "-b", "main", "source")
            with chdir("source"):
                git("config", "user.name", "Test")
                git("config", "user.email", "test@example.org")
                git("config", "commit.gpgsign", "false")
                git("config", "uploadpack.allowFilter", "true")
                Path("ladder").mkdir()
                for race in "ZTPX":
                    Path(f"ladder/Mothman-{race}.zip").write_text("old")
                git("add", "ladder")
                git("commit", "-qm", "before")
                before = git("rev-parse", "HEAD")
                Path("ladder/Mothman-Z.zip").write_text("new")
                git("commit", "-qam", "build")
                partial = git("rev-parse", "HEAD")
                for race in "TPX":
                    Path(f"ladder/Mothman-{race}.zip").write_text("new")
                git("commit", "-qam", "release")
                git("commit", "--allow-empty", "-qm", "review tools")
            git("clone", "-q", "--depth=2", Path("source").resolve().as_uri(), "runner")
            specs = [
                (0, race, cohort, f"ladder/Mothman-{race}.zip", race)
                for race in "ZTPX"
                for cohort in ("v1", "v2", "vc")
            ]
            with (
                chdir("runner"),
                patch.object(
                    policy, "select", return_value={"v1", "v2", "vc"}
                ) as select,
            ):
                targets = push_targets(specs, before)
                self.assertCountEqual(targets, specs)
                self.assertEqual(select.call_args.args[2], set(policy.PACKAGES))
                self.assertEqual(set(select.call_args.args[1]), set(policy.PACKAGES))
                self.assertEqual([s[2] for s in targets[-4:]], ["v1"] * 4)
                self.assertCountEqual(push_targets(specs, partial), specs[3:])
                self.assertEqual(push_targets(specs, git("rev-parse", "HEAD~1")), [])

    def test_unreviewed_or_inconsistent_uploads_are_held(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ladder").mkdir()
            before = dict.fromkeys(policy.PACKAGES, "f" * 40)
            changed = set(policy.PACKAGES)
            for name in changed:
                with zipfile.ZipFile(root / name, "w") as z:
                    z.writestr(
                        "config.json",
                        json.dumps(
                            {
                                "BotName": Path(name).stem,
                                "BuildVersion": "a548758c6715",
                            }
                        ),
                    )
            with self.assertRaisesRegex(ValueError, "No new"):
                policy.select(root, before, changed)
            with (
                patch.object(policy, "versions", return_value="b" * 12),
                self.assertRaises(ValueError),
            ):
                policy.select(root, policy.BROKEN, changed)
            with patch.object(policy, "GAS_FIX", {}):
                self.assertEqual(
                    policy.select(root, policy.BROKEN, changed), {"v1", "v2", "vc"}
                )
            changed.add(policy.RECEIPT)
            counts = {"Mothman-" + r + v: 10 for r in "PTZX" for v in ("", "2", "C")}
            proof = {
                "before": before,
                "build": "a548758c6715",
                "sha256": policy.digests(root),
                "candidate": "new",
                "baseline": "old",
                "exposure": {
                    "counts": counts,
                    "eligible": True,
                    "reasons": [],
                    "uploads": dict.fromkeys(counts, "2026-12-17T20:55:00+00:00"),
                },
                "local": {
                    "eligible": True,
                    "reasons": [],
                    "pairs": 48,
                    "gained": 7,
                    "lost": 0,
                    "p_value": 1 / 128,
                    "sample": [
                        [
                            f"Mothman-{'PTZX'[i % 4]}2",
                            ("Protoss", "Terran", "Zerg", "Zerg")[i % 4],
                            int(i < 7),
                        ]
                        for i in range(48)
                    ],
                    "baseline": "old",
                    "candidate": "new",
                },
            }

            def select():
                (root / policy.RECEIPT).write_text(json.dumps(proof))
                return policy.select(root, before, changed)

            self.assertEqual(select(), {"v2"})
            local = proof["local"]
            with (
                patch.dict(local, p_value=0.01, gained=1),
                self.assertRaises(ValueError),
            ):
                select()
            with (
                patch.dict(local, sample=local["sample"][:-1]),
                self.assertRaises(ValueError),
            ):
                select()
            rows = local["sample"]
            for bad in (["Mothman-PC", "Protoss", 1], ["Mothman-P2", "Zerg", 1]):
                with (
                    patch.dict(local, sample=[bad] + rows[1:]),
                    self.assertRaises(ValueError),
                ):
                    select()
            with (
                patch.dict(proof["exposure"], uploads={}),
                self.assertRaises(ValueError),
            ):
                select()
            counts["Mothman-X2"] = 9
            with self.assertRaises(ValueError):
                select()
            counts["Mothman-X2"] = 10
            proof["local"]["eligible"] = False
            with self.assertRaises(ValueError):
                select()
            proof["local"]["eligible"] = True
            with (root / policy.PACKAGES[0]).open("ab") as f:
                f.write(b"edited")
            with self.assertRaises(ValueError):
                select()

    def test_missing_base_cannot_silently_deploy(self):
        for before in ("", "0" * 40, "HEAD~1"):
            with self.assertRaises(ValueError):
                push_targets([], before)


if __name__ == "__main__":
    unittest.main()
