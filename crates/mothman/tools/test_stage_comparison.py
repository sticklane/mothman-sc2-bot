import hashlib
import json
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import native_archive
import stage_comparison
import stage_native_v1


class StageComparisonTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="mothman-comparison-")
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.map = root / "TestMap.SC2Map"
        self.map.write_bytes(b"MPQ\x1a test map")
        self.slots = root / "slots"
        self.destination = root / "comparison"
        self.reference = root / "reference.json"
        self.controls = root / "controls"
        self.controls.mkdir()
        self.binary = root / "matchplay"
        self.binary.write_bytes(b"#!/bin/sh\nexit 41\n")
        self.binary.chmod(0o755)

        reference = {}
        for name, race in native_archive.RACES.items():
            source = self.controls / f"{name}.zip"
            config = {"BotName": name, "BotRace": race, "BotPath": f"bots/{name}.rkt"}
            with zipfile.ZipFile(source, "w") as archive:
                for member in native_archive.CONFIG_NAMES:
                    archive.writestr(member, json.dumps(config))
                archive.writestr(name, b"Racket control")
                archive.writestr("run.py", stage_comparison.RUNNER_NAMES)
            target = f"{name}2"
            rebuilt = root / f"{target}.zip"
            stage_comparison.rebuild_v2(source, rebuilt, name, target)
            for bot, path in ((name, source), (target, rebuilt)):
                reference[bot] = hashlib.md5(
                    path.read_bytes(), usedforsecurity=False
                ).hexdigest()
        self.reference.write_bytes(
            native_archive.json_bytes({"snapshot": "release", "md5": reference})
        )

        patcher = patch.object(native_archive, "LADDER_SOURCE", self.controls)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.stage_native(self.slots)

    def stage_native(self, destination, **options):
        with (
            patch.object(native_archive, "load_binary", side_effect=Path.read_bytes),
            patch.object(
                native_archive, "load_caps", return_value=("pro", ("540", "260", "900"))
            ),
        ):
            stage_native_v1.stage(self.binary, destination, **options)

    def test_stages_matched_v1_and_v2_packages_and_map(self):
        output = stage_comparison.stage(
            self.slots, self.destination, self.reference, self.map, seed=23
        )
        report = json.loads(output.read_bytes())
        matches = json.loads((self.destination / "matches.json").read_bytes())
        self.assertEqual([match["random_seed"] for match in matches], [23, 24, 25, 26])
        self.assertEqual(
            [match["bot"] for match in matches], list(stage_comparison.MATCH_ORDER)
        )
        self.assertEqual(
            (self.destination / "maps" / self.map.name).read_bytes(),
            self.map.read_bytes(),
        )
        self.assertEqual(len(list((self.destination / "ladder").iterdir())), 8)
        for match in matches:
            name = match["bot"]
            target = match["opponent"]
            self.assertEqual(target, f"{name}2")
            self.assertEqual(match["map"], self.map.stem)
            slot = report["slots"][name]
            self.assertEqual(slot["rust_dry_run"]["status"], "DRY_RUN_OK")
            with zipfile.ZipFile(self.destination / slot["racket_archive"]) as archive:
                self.assertIn(target, archive.namelist())
                self.assertNotIn(name, archive.namelist())
                self.assertEqual(
                    json.loads(archive.read("config.json"))["BotName"], target
                )
                self.assertTrue(
                    archive.read("run.py").startswith(f'("{target}",'.encode())
                )
        with self.assertRaises(FileExistsError):
            stage_comparison.stage(
                self.slots, self.destination, self.reference, self.map
            )

    def test_one_candidate_plays_all_three_fixed_controls(self):
        output = stage_comparison.stage(
            self.slots,
            self.destination,
            self.reference,
            self.map,
            seed=50,
            candidate="Mothman-X",
        )
        report = json.loads(output.read_bytes())
        self.assertEqual(report["candidate"], "Mothman-X")
        path = self.destination / "matches.json"
        self.assertEqual(
            report["matches_sha256"], hashlib.sha256(path.read_bytes()).hexdigest()
        )
        self.assertEqual(
            [
                (m["bot"], m["opponent"], m["random_seed"])
                for m in json.loads(path.read_bytes())
            ],
            [("Mothman-X", f"Mothman-{r}2", 50 + i) for i, r in enumerate("PTZ")],
        )

    def test_rejects_a_tampered_native_zip_before_publishing(self):
        archive = self.slots / "Mothman-P.zip"
        archive.write_bytes(archive.read_bytes() + b"tampered")
        with self.assertRaisesRegex(ValueError, "Rust archive SHA-256 mismatch"):
            stage_comparison.stage(
                self.slots, self.destination, self.reference, self.map
            )
        self.assertFalse(self.destination.exists())

    def test_support_tech_must_match_the_staged_packages(self):
        experimental = self.slots.with_name("support-tech")
        self.stage_native(experimental, support_tech=True)

        for slots, enabled in ((self.slots, True), (experimental, False)):
            with (
                self.subTest(support_tech=enabled),
                self.assertRaisesRegex(ValueError, "manifest does not match"),
            ):
                stage_comparison.stage(
                    slots,
                    self.destination,
                    self.reference,
                    self.map,
                    support_tech=enabled,
                )
            self.assertFalse(self.destination.exists())

        output = stage_comparison.stage(
            experimental, self.destination, self.reference, self.map, support_tech=True
        )
        report = json.loads(output.read_bytes())
        for name, slot in report["slots"].items():
            self.assertEqual(
                slot["rust_dry_run"]["policy"].get("support_tech"),
                None if name == "Mothman-Z" else True,
            )
            with zipfile.ZipFile(self.destination / slot["rust_archive"]) as archive:
                self.assertEqual(
                    b" --support-tech" in archive.read(name), name != "Mothman-Z"
                )
        self.assertEqual(
            (self.slots / "Mothman-Z.zip").read_bytes(),
            (experimental / "Mothman-Z.zip").read_bytes(),
        )

    def test_support_wait_applies_to_all_races_independently_of_support_tech(self):
        for tech in (False, True):
            with self.subTest(support_tech=tech):
                staged = self.slots.with_name(f"wait-{tech}")
                destination = self.destination.with_name(f"compare-wait-{tech}")
                self.stage_native(staged, support_tech=tech, wait_for_support=True)
                with self.assertRaisesRegex(ValueError, "manifest does not match"):
                    stage_comparison.stage(
                        staged, destination, self.reference, self.map, support_tech=tech
                    )
                output = stage_comparison.stage(
                    staged,
                    destination,
                    self.reference,
                    self.map,
                    support_tech=tech,
                    wait_for_support=True,
                )
                for name, slot in json.loads(output.read_bytes())["slots"].items():
                    policy = slot["rust_dry_run"]["policy"]
                    self.assertIs(policy["wait_for_support"], True)
                    self.assertEqual(
                        "support_tech" in policy, tech and name != "Mothman-Z"
                    )
                    with zipfile.ZipFile(destination / slot["rust_archive"]) as archive:
                        self.assertIn(b" --wait-for-support", archive.read(name))

    def test_native_slot_preserves_the_separate_racket_control(self):
        reference = json.loads(self.reference.read_bytes())
        name = "Mothman-T"
        original = reference["md5"][name]
        reference["md5"][name] = "e" * 32
        reference["racket_sources"] = {name: original}
        self.reference.write_bytes(native_archive.json_bytes(reference))
        report = stage_comparison.stage(
            self.slots, self.destination, self.reference, self.map
        )
        self.assertEqual(
            json.loads(report.read_bytes())["slots"][name]["racket_source_md5"],
            original,
        )

    def test_rejects_mismatched_source_or_rebuilt_release_md5(self):
        original = json.loads(self.reference.read_bytes())
        for name in ("Mothman-P", "Mothman-P2"):
            with self.subTest(name=name):
                modified = {"md5": original["md5"] | {name: "0" * 32}}
                self.reference.write_bytes(native_archive.json_bytes(modified))
                with self.assertRaisesRegex(
                    ValueError, f"{name}: release reference MD5 mismatch"
                ):
                    stage_comparison.stage(
                        self.slots, self.destination, self.reference, self.map
                    )
                self.assertFalse(self.destination.exists())


if __name__ == "__main__":
    unittest.main()
