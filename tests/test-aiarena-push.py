"""Exercise deployment selection on an actual shallow multi-commit push."""

import subprocess
import sys
import tempfile
import unittest
from contextlib import chdir
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from aiarena_push import push_targets


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


class PushTests(unittest.TestCase):
    def test_shallow_push_ending_with_tools_keeps_earlier_packages(self):
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            git("init", "-q", "-b", "main", "source")
            with chdir("source"):
                git("config", "user.name", "Test")
                git("config", "user.email", "test@example.org")
                git("config", "commit.gpgsign", "false")
                git("config", "uploadpack.allowFilter", "true")
                Path("ladder").mkdir()
                for race in "ZT":
                    Path(f"ladder/Mothman-{race}.zip").write_text("old")
                git("add", "ladder")
                git("commit", "-qm", "before")
                before = git("rev-parse", "HEAD")
                Path("ladder/Mothman-Z.zip").write_text("new")
                git("commit", "-qam", "build")
                git("commit", "--allow-empty", "-qm", "review tools")
            git("clone", "-q", "--depth=2", Path("source").resolve().as_uri(), "runner")
            specs = [
                (0, race, cohort, f"ladder/Mothman-{race}.zip", race)
                for race in "ZT"
                for cohort in ("v1", "v2", "vc")
            ]
            with chdir("runner"):
                self.assertEqual(push_targets(specs, before), specs[1:3])
                self.assertEqual(push_targets(specs, git("rev-parse", "HEAD~1")), [])

    def test_missing_base_cannot_silently_deploy(self):
        for before in ("", "0" * 40, "HEAD~1"):
            with self.assertRaises(ValueError):
                push_targets([], before)


if __name__ == "__main__":
    unittest.main()
