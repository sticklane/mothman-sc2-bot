import fcntl
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from rattle import CONTRACTS, SOURCE, build, extract, main, prepare


class RattleContracts(unittest.TestCase):
    def test_module_uses_each_current_rust_body(self):
        with tempfile.TemporaryDirectory() as parent:
            work = Path(parent) / "proof"
            prepare(work, Path(parent) / "checkout")
            first = (work / "src/lib.rt").read_text()
            self.assertEqual(first.count("#[total]"), len(CONTRACTS))
            for file, name, _ in CONTRACTS:
                source = (SOURCE / file).read_text()
                _, tail = source.split(f"pub fn {name}(", 1)
                body = tail.split("{", 1)[1].split("}", 1)[0]
                self.assertIn("{" + body + "}", first)
                self.assertIn(f"pub fn {name}(", first)
            prepare(work, Path(parent) / "checkout")
            self.assertEqual((work / "src/lib.rt").read_text(), first)

    def test_do_not_silently_drop_missing_changed_or_ambiguous_functions(self):
        definition = "pub fn test(x: bool) -> bool { x }"
        for source in (
            "",
            definition + "\n" + definition,
            definition.replace("{ x }", "{ if x { x } else { false } }"),
        ):
            with self.assertRaises(ValueError):
                extract(source, "test", "x")

    def test_does_not_overwrite_an_unrelated_workspace(self):
        with tempfile.TemporaryDirectory() as parent, self.assertRaises(ValueError):
            prepare(Path(parent), Path(parent))

    def test_leaves_an_unrelated_output_base_alone(self):
        with (
            tempfile.TemporaryDirectory() as parent,
            patch("rattle.subprocess.run") as run,
        ):
            root = Path(parent)
            cache = root / "cache"
            output = cache / "mothman-rattle-output"
            output.mkdir(parents=True)
            original = output / "existing"
            original.write_text("keep this")
            with self.assertRaises(ValueError):
                build("bazel", root / "checkout", root / "proof", cache, 2)
            self.assertEqual(list(output.iterdir()), [original])
            self.assertEqual(original.read_text(), "keep this")
            self.assertFalse((root / "proof").exists())
            run.assert_not_called()

    def test_shared_cache_uses_one_output_base_with_separate_inputs(self):
        with (
            tempfile.TemporaryDirectory() as parent,
            patch("rattle.subprocess.run") as run,
        ):
            root = Path(parent)
            cache = root / "cache"
            first, second = root / "one", root / "two"
            build("bazel", root / "rattle-one", first, cache, 2)
            build("bazel", root / "rattle-two", second, cache, 2)
            build("bazel", root / "rattle-two", second, root / "other-cache", 2)
            calls = run.call_args_list
            self.assertEqual(
                [call.kwargs["cwd"] for call in calls], [first, second, second]
            )
            option = f"--output_base={cache / 'mothman-rattle-output'}"
            self.assertIn(option, calls[0].args[0])
            self.assertEqual(calls[0].args[0], calls[1].args[0])
            self.assertNotIn(option, calls[2].args[0])
            self.assertIn(
                str(root / "rattle-one"), (first / "MODULE.bazel").read_text()
            )
            self.assertIn(
                str(root / "rattle-two"), (second / "MODULE.bazel").read_text()
            )

    def test_default_cache_survives_a_new_trial_directory(self):
        with tempfile.TemporaryDirectory() as parent, patch("rattle.build") as run:
            root = Path(parent).resolve()
            (root / "build").mkdir()
            (root / "build/rattle").touch()
            for trial in ("first", "second"):
                argv = ["rattle.py", str(root), str(root / trial / "proof")]
                with (
                    patch("sys.argv", argv),
                    patch("rattle.Path.home", return_value=root),
                ):
                    main()
            self.assertEqual(
                [call.args[3] for call in run.call_args_list],
                [root / "sc2-local-arena/rattle-cache"] * 2,
            )

    def test_build_holds_workspace_and_cache_locks_until_bazel_exits(self):
        with tempfile.TemporaryDirectory() as parent:
            root = Path(parent)
            cache = root / "cache"

            def try_lock(directory, *, blocked):
                fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    if blocked:
                        with self.assertRaises(BlockingIOError):
                            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    else:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                finally:
                    os.close(fd)

            def verify_locks(*args, **kwargs):
                try_lock(root, blocked=True)
                try_lock(cache, blocked=True)

            with patch("rattle.subprocess.run", side_effect=verify_locks):
                build("bazel", root / "checkout", root / "proof", cache, 2)
            try_lock(root, blocked=False)
            try_lock(cache, blocked=False)
