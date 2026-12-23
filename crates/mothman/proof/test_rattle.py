import tempfile
import unittest
from pathlib import Path

from rattle import CONTRACTS, SOURCE, extract, prepare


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
