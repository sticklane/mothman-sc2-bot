"""Exercise deployment selection on an actual shallow multi-commit push."""

import subprocess
import sys
import tempfile
import unittest
from contextlib import chdir
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from aiarena_push import push_targets, saved_upload


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


class PushTests(unittest.TestCase):
    def test_upload_readback_requires_the_requested_state(self):
        current = dict(id=9, bot_zip_updated="2026-12-17T12:00:00Z",
                       bot_zip_md5hash="c" * 32, bot_data_enabled=True)
        for value in (None, [], {}, dict(current, id=8), dict(current, bot_zip_updated=None),
                      dict(current, bot_data_enabled=False), dict(current, bot_zip_md5hash="a" * 32)):
            self.assertIsNone(saved_upload(lambda path: value, 9, "c" * 32))
        calls = []
        self.assertEqual(saved_upload(lambda path: calls.append(path) or current, 9, "c" * 32), current)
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
            with chdir("runner"):
                targets = push_targets(specs, before)
                self.assertCountEqual(targets, specs)
                self.assertEqual([s[2] for s in targets[-4:]], ["v1"] * 4)
                self.assertCountEqual(push_targets(specs, partial), specs[3:])
                self.assertEqual(push_targets(specs, git("rev-parse", "HEAD~1")), [])

    def test_missing_base_cannot_silently_deploy(self):
        for before in ("", "0" * 40, "HEAD~1"):
            with self.assertRaises(ValueError):
                push_targets([], before)


if __name__ == "__main__":
    unittest.main()
