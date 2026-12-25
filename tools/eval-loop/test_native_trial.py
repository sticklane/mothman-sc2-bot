import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from native_trial import TARGET, build, sha256


class NativeTrialTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.crate = self.root / "mothman"
        (self.crate / "src").mkdir(parents=True)
        for name in ("Cargo.lock", "Cargo.toml", "src/lib.rs"):
            (self.crate / name).write_text(name)

    @patch.dict(
        "os.environ",
        {
            "CARGO_TARGET_DIR": "/old",
            "CARGO_BUILD_BUILD_DIR": "/old",
            "CARGO_BUILD_TARGET_DIR": "/old",
        },
    )
    @patch("native_trial.subprocess.run")
    def test_isolate_same_name_and_record_binaries(self, run):
        def compile_trial(args, *, check, cwd, env):
            self.assertTrue(check)
            self.assertNotIn("CARGO_TARGET_DIR", env)
            self.assertNotIn("CARGO_BUILD_BUILD_DIR", env)
            self.assertNotIn("CARGO_BUILD_TARGET_DIR", env)
            target = Path(args[args.index("--target-dir") + 1])
            self.assertEqual(target.parent, cwd.parent)
            release = target / TARGET / "release"
            release.mkdir(parents=True)
            (release / "matchplay").write_bytes((cwd / "src/lib.rs").read_bytes())

        run.side_effect = compile_trial
        for arm in ("A", "B"):
            (self.crate / "src/lib.rs").write_text(arm)
            dest = self.root / arm
            manifest = build(self.crate, dest, ["matchplay"], "stable")
            self.assertEqual((dest / "matchplay").read_text(), arm)
            self.assertEqual(
                {f.name for f in dest.iterdir()}, {"matchplay", "crate", "trial.json"}
            )
            self.assertEqual(manifest, json.loads((dest / "trial.json").read_bytes()))
            self.assertEqual(
                manifest["files"]["src/lib.rs"], sha256(dest / "matchplay")
            )
            self.assertEqual(
                manifest["binaries"]["matchplay"], sha256(dest / "matchplay")
            )
            with self.assertRaises(FileExistsError):
                build(self.crate, dest, ["matchplay"], "stable")
        self.assertEqual(run.call_count, 2)

    @patch("native_trial.subprocess.run")
    def test_reject_source_change(self, run):
        def change(*args, cwd, **kwargs):
            (cwd / "src/lib.rs").write_text("swapped")

        run.side_effect = change
        dest = self.root / "trial"
        with self.assertRaisesRegex(ValueError, "changed during build"):
            build(self.crate, dest, ["guards"], "stable")
        self.assertFalse((dest / "trial.json").exists())
        self.assertEqual(list(dest.iterdir()), [dest / "crate"])
