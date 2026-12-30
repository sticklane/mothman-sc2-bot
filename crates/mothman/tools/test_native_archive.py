import hashlib
import json
import shutil
import subprocess
import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path
from unittest.mock import patch

import native_archive


class NativeArchiveTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="mothman-native-archive-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.source = self.root / "source.zip"
        self.binary = self.root / "stub"
        self.binary.write_text(
            '#!/bin/sh\nprintf "%s\\n" "$PWD" "$@"\nexit 19\n', encoding="utf-8"
        )
        self.binary.chmod(0o755)
        self.output = self.root / "output"
        self.config = {
            "BotName": "Mothman-X",
            "BotRace": "Random",
            "BotPath": "bots/Mothman-R.rkt",
            "BuildVersion": "archived-build",
        }

    def write_profile(self, second=None, duplicate=False):
        with zipfile.ZipFile(self.source, "w") as archive:
            archive.writestr("config.json", json.dumps(self.config))
            archive.writestr(
                "bot_config.json", json.dumps(self.config if second is None else second)
            )
            archive.writestr(self.config["BotName"], b"old entry point")
            if duplicate:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", UserWarning)
                    archive.writestr("config.json", json.dumps(self.config))

    def test_support_tech_requires_gas(self):
        with self.assertRaisesRegex(ValueError, "--support-tech requires --gas"):
            native_archive.build_archive(
                self.binary, self.source, self.output, support_tech=True
            )

    def test_support_wait_requires_gas_and_a_standard_profile(self):
        with self.assertRaisesRegex(ValueError, "--wait-for-support requires --gas"):
            native_archive.build_archive(
                self.binary, self.source, self.output, wait_for_support=True
            )
        with self.assertRaisesRegex(ValueError, "requires a standard profile"):
            native_archive.build_archive(
                self.binary,
                self.source,
                self.output,
                name="Mothman-XC",
                cheese_profile="auto",
                gas=True,
                expand=True,
                wait_for_support=True,
            )

    def test_manager_argv_cwd_and_exit_status_from_clean_extraction(self):
        self.write_profile()
        with patch.object(
            native_archive, "load_binary", return_value=self.binary.read_bytes()
        ):
            result = native_archive.build_archive(self.binary, self.source, self.output)
            original = result.read_bytes()
            with self.assertRaises(FileExistsError):
                native_archive.build_archive(self.binary, self.source, self.output)
            self.assertEqual(result.read_bytes(), original)
        self.assertEqual(result.name, "Mothman-X.zip")
        extracted = self.root / "extracted archive"
        with zipfile.ZipFile(result) as archive:
            self.assertEqual(
                set(archive.namelist()),
                {
                    "Mothman-X",
                    "matchplay",
                    "config.json",
                    "bot_config.json",
                    "native_manifest.json",
                },
            )
            self.assertEqual(
                archive.getinfo("matchplay").external_attr >> 16 & 0o777, 0o755
            )
            self.assertEqual(
                archive.read("config.json"), archive.read("bot_config.json")
            )
            self.assertEqual(
                json.loads(archive.read("config.json")),
                {"BotName": "Mothman-X", "BotRace": "Random", "BotPath": "Mothman-X"},
            )
            manifest = json.loads(archive.read("native_manifest.json"))
            self.assertEqual(
                manifest["caps"], {"apm": 540, "epm": 260, "burst_apm": 900}
            )
            self.assertEqual(manifest["policy"], {"gas": False, "expand": False})
            self.assertEqual(manifest["profile_archive_config"], self.config)
            self.assertEqual(
                manifest["profile_archive_sha256"],
                hashlib.sha256(self.source.read_bytes()).hexdigest(),
            )
            self.assertEqual(
                manifest["matchplay_sha256"],
                hashlib.sha256(self.binary.read_bytes()).hexdigest(),
            )
            archive.extractall(extracted)
        entry = extracted / "Mothman-X"
        entry.chmod(0o770)
        self.assertFalse((extracted / "matchplay").stat().st_mode & 0o100)
        manager_args = [
            "--GamePort",
            "5002",
            "--StartPort",
            "5100",
            "--LadderServer",
            "127.0.0.1",
            "--OpponentId",
            "opponent: value with spaces; literal $()",
            "--BotName",
            "Mothman-X",
        ]
        run = subprocess.run(
            [entry, *manager_args],
            check=False,
            cwd=self.root,
            capture_output=True,
            text=True,
            timeout=5,
        )
        self.assertEqual(run.returncode, 19, run.stderr)
        self.assertEqual(
            run.stdout.splitlines(),
            [
                str(extracted),
                "--race",
                "Random",
                "--caps",
                "540.0",
                "260.0",
                "900.0",
                *manager_args,
            ],
        )

    def test_dry_run_checks_extracted_files_without_executing_matchplay(self):
        self.write_profile()
        with patch.object(
            native_archive, "load_binary", return_value=self.binary.read_bytes()
        ):
            result = native_archive.build_archive(
                self.binary, self.source, self.output, gas=True, expand=True
            )
        extracted = self.root / "extracted archive"
        with zipfile.ZipFile(result) as archive:
            archive.extractall(extracted)
        entry = extracted / "Mothman-X"
        entry.chmod(0o770)

        def preview(*args, program=entry):
            return subprocess.run(
                [program, *args],
                check=False,
                cwd=self.root,
                capture_output=True,
                text=True,
                timeout=5,
            )

        run = preview("--dry-run")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(
            json.loads(run.stdout),
            {
                "status": "DRY_RUN_OK",
                "engine": "rust_native_matchplay",
                "bot_name": "Mothman-X",
                "resolved_race": "Random",
                "started_as_random": True,
                "cheese_mode": False,
                "fairplay_profile": "pro-balanced-2026",
                "caps": {"apm": 540, "epm": 260, "burst_apm": 900},
                "policy": {"gas": True, "expand": True},
                "matchplay_sha256": hashlib.sha256(
                    self.binary.read_bytes()
                ).hexdigest(),
            },
        )
        self.assertFalse((extracted / "matchplay").stat().st_mode & 0o100)
        launch = preview("--GamePort", "5002")
        self.assertEqual(launch.returncode, 19, launch.stderr)
        self.assertEqual(
            launch.stdout.splitlines()[-4:], ["--gas", "--expand", "--GamePort", "5002"]
        )
        for member in (
            "matchplay",
            "config.json",
            "bot_config.json",
            "native_manifest.json",
        ):
            with self.subTest(member=member):
                file = extracted / member
                original = file.read_bytes()
                file.write_bytes(original + b" ")
                invalid = preview("--dry-run")
                self.assertEqual(invalid.returncode, 1)
                self.assertEqual(invalid.stdout, "")
                self.assertIn("digest mismatch", invalid.stderr)
                file.write_bytes(original)

        invalid = preview("--GamePort", "5002", "--dry-run")
        self.assertEqual(invalid.returncode, 1)
        self.assertEqual(invalid.stdout, "")
        self.assertIn("must be used alone", invalid.stderr)
        renamed = entry.rename(extracted / "Mothman-XC")
        invalid = preview("--dry-run", program=renamed)
        self.assertEqual(invalid.returncode, 1)
        self.assertIn("wrong profile entry point name", invalid.stderr)

    def test_rejects_conflicting_and_duplicate_configs(self):
        self.write_profile(second={**self.config, "BotRace": "Terran"})
        with self.assertRaisesRegex(ValueError, "disagree"):
            native_archive.load_profile(self.source)
        self.write_profile(duplicate=True)
        with self.assertRaisesRegex(ValueError, "expected one small config.json"):
            native_archive.load_profile(self.source)

    def test_rejects_unsupported_or_implicit_alias_profiles_and_mismatched_race(self):
        original = self.config.copy()
        for overrides in (
            {"BotName": "Mothman-XC"},
            {"BotName": "Mothman-X2"},
            {"BotRace": "Zerg"},
            {"CheeseMode": True},
        ):
            with self.subTest(overrides=overrides):
                self.config = {**original, **overrides}
                self.write_profile()
                with self.assertRaises(ValueError):
                    native_archive.load_profile(self.source)

    def test_v2_alias_names_preserve_source_race_and_launcher_identity(self):
        with (
            patch.object(
                native_archive, "load_binary", return_value=self.binary.read_bytes()
            ),
            patch.object(
                native_archive,
                "load_caps",
                return_value=("pro-balanced-2026", ("540", "260", "900")),
            ),
        ):
            for base, race in native_archive.RACES.items():
                alias = f"{base}2"
                with self.subTest(alias=alias):
                    self.config.update(BotName=base, BotRace=race)
                    self.write_profile()
                    result = native_archive.build_archive(
                        self.binary, self.source, self.output, name=alias
                    )
                    self.assertEqual(result.name, f"{alias}.zip")
                    extracted = self.root / alias
                    with zipfile.ZipFile(result) as archive:
                        self.assertNotIn(base, archive.namelist())
                        config = {"BotName": alias, "BotPath": alias, "BotRace": race}
                        for member in native_archive.CONFIG_NAMES:
                            self.assertEqual(json.loads(archive.read(member)), config)
                        manifest = json.loads(archive.read("native_manifest.json"))
                        self.assertEqual(
                            manifest["profile_archive_config"], self.config
                        )
                        self.assertEqual(manifest["name"], alias)
                        self.assertEqual(manifest["race"], race)
                        archive.extractall(extracted)
                    entry = extracted / alias
                    entry.chmod(0o755)
                    run = subprocess.run(
                        [entry, "--dry-run"], check=True, capture_output=True, timeout=5
                    )
                    preview = json.loads(run.stdout)
                    self.assertEqual(preview["bot_name"], alias)
                    self.assertEqual(preview["resolved_race"], race)
                    self.assertEqual(preview["started_as_random"], race == "Random")
                    self.assertFalse(preview["cheese_mode"])

    def test_alias_must_match_exact_source_identity(self):
        self.write_profile()
        for name in ("Mothman-P2", "mothman-X2", "Mothman-XC"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "match"):
                native_archive.load_profile(self.source, name=name)

        self.config["BotName"] = "Mothman-X2"
        self.write_profile()
        config, _ = native_archive.load_profile(self.source, name="Mothman-X2")
        self.assertEqual(config, self.config)

    def test_ladder_ids_select_exact_release_names_and_use_the_matching_base_archive(
        self,
    ):
        identities = {
            1458: ("Mothman-Z", "Zerg"),
            1459: ("Mothman-T", "Terran"),
            1460: ("Mothman-P", "Protoss"),
            1461: ("Mothman-X", "Random"),
            1505: ("Mothman-Z2", "Zerg"),
            1506: ("Mothman-T2", "Terran"),
            1507: ("Mothman-P2", "Protoss"),
            1508: ("Mothman-X2", "Random"),
        }
        with (
            patch.object(native_archive, "LADDER_SOURCE", self.root),
            patch.object(
                native_archive, "load_binary", return_value=self.binary.read_bytes()
            ),
            patch.object(
                native_archive, "load_caps", return_value=("pro", ("540", "260", "900"))
            ),
        ):
            for bot_id, (name, race) in identities.items():
                with self.subTest(bot_id=bot_id):
                    base = name.removesuffix("2")
                    self.source = self.root / f"{base}.zip"
                    self.config.update(BotName=base, BotRace=race)
                    self.write_profile()
                    result = native_archive.build_archive(
                        self.binary, None, self.output, ladder_bot_id=bot_id
                    )
                    with zipfile.ZipFile(result) as archive:
                        manifest = json.loads(archive.read("native_manifest.json"))
                        config = json.loads(archive.read("config.json"))
                        entry = self.root / name
                        entry.write_bytes(archive.read(name))
                        if bot_id == 1508:
                            archive.extractall(self.root)
                            entry.chmod(0o755)
                            preview = subprocess.run(
                                [entry, "--dry-run"],
                                check=True,
                                capture_output=True,
                                timeout=5,
                            )
                            self.assertEqual(
                                json.loads(preview.stdout)["ladder_bot_id"], bot_id
                            )
                    self.assertEqual(result.name, f"{name}.zip")
                    self.assertEqual(
                        config, {"BotName": name, "BotRace": race, "BotPath": name}
                    )
                    self.assertEqual(manifest["ladder_bot_id"], bot_id)
                    self.assertEqual(manifest["profile_archive_config"], self.config)
                    self.assertEqual(
                        manifest["policy"], {"gas": False, "expand": False}
                    )

    def test_ladder_selection_fails_closed_for_unknown_and_conflicting_sources(
        self,
    ):
        self.write_profile()
        for bot_id in (1457, 9123, True, "1461"):
            with (
                self.subTest(bot_id=bot_id),
                self.assertRaisesRegex(ValueError, "ladder bot ID"),
            ):
                native_archive.build_archive(
                    self.binary, self.source, self.output, ladder_bot_id=bot_id
                )
        for bot_id in (1518, 1519, 1520, 1521, 1602, 1603, 1604, 1605):
            with (
                self.subTest(bot_id=bot_id),
                self.assertRaises(ValueError),
            ):
                native_archive.build_archive(
                    self.binary, self.source, self.output, ladder_bot_id=bot_id
                )
        with self.assertRaisesRegex(ValueError, "choose either"):
            native_archive.build_archive(
                self.binary,
                self.source,
                self.output,
                ladder_bot_id=1461,
                name="Mothman-X",
            )
        with self.assertRaisesRegex(ValueError, "must match the source profile"):
            native_archive.build_archive(
                self.binary, self.source, self.output, ladder_bot_id=1505
            )
        with self.assertRaisesRegex(ValueError, "--cheese-profile requires --name"):
            native_archive.build_archive(
                self.binary,
                self.source,
                self.output,
                ladder_bot_id=1461,
                cheese_profile="auto",
            )
        self.assertFalse(self.output.exists())

    def test_all_16_playstyle_pools_macro_greed_cheese_and_timing_attack(self):
        specs = [
            (1458, "Mothman-Z", "Zerg", {"gas": True, "expand": True, "wait_for_support": True}, {"gas": True, "expand": True, "wait_for_support": True}, False, None),
            (1459, "Mothman-T", "Terran", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True}, False, None),
            (1460, "Mothman-P", "Protoss", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True}, False, None),
            (1461, "Mothman-X", "Random", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True}, False, None),
            (1505, "Mothman-Z2", "Zerg", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "macro_greed": True}, {"gas": True, "expand": True, "wait_for_support": True, "macro_greed": True}, False, None),
            (1506, "Mothman-T2", "Terran", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "macro_greed": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "macro_greed": True}, False, None),
            (1507, "Mothman-P2", "Protoss", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "macro_greed": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "macro_greed": True}, False, None),
            (1508, "Mothman-X2", "Random", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "macro_greed": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "macro_greed": True}, False, None),
            (1518, "Mothman-ZC", "Zerg", {"gas": True, "expand": True, "rush_goal": True}, {"rush_goal": True, "gas": True, "expand": True}, True, "rush-goal"),
            (1519, "Mothman-TC", "Terran", {"gas": True, "expand": True, "rush_goal": True}, {"rush_goal": True, "gas": True, "expand": True}, True, "rush-goal"),
            (1520, "Mothman-PC", "Protoss", {"gas": True, "expand": True, "rush_goal": True}, {"rush_goal": True, "gas": True, "expand": True}, True, "rush-goal"),
            (1521, "Mothman-XC", "Random", {"gas": True, "expand": True, "rush_goal": True}, {"rush_goal": True, "gas": True, "expand": True}, True, "rush-goal"),
            (1602, "Mothman-ZR", "Zerg", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "timing_attack": True}, {"gas": True, "expand": True, "wait_for_support": True, "timing_attack": True}, False, None),
            (1603, "Mothman-TR", "Terran", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "timing_attack": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "timing_attack": True}, False, None),
            (1604, "Mothman-PR", "Protoss", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "timing_attack": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "timing_attack": True}, False, None),
            (1605, "Mothman-XR", "Random", {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "timing_attack": True}, {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True, "timing_attack": True}, False, None),
        ]
        with (
            patch.object(native_archive, "LADDER_SOURCE", self.root),
            patch.object(
                native_archive, "load_binary", return_value=self.binary.read_bytes()
            ),
            patch.object(
                native_archive, "load_caps", return_value=("pro", ("540", "260", "900"))
            ),
        ):
            for base, race in native_archive.RACES.items():
                self.source = self.root / f"{base}.zip"
                self.config.update(BotName=base, BotRace=race)
                self.write_profile()
            for bot_id, name, race, kwargs, exp_policy, exp_cheese, exp_prof in specs:
                with self.subTest(bot_id=bot_id, name=name):
                    result = native_archive.build_archive(
                        self.binary, None, self.output, ladder_bot_id=bot_id, **kwargs
                    )
                    self.assertEqual(result.name, f"{name}.zip")
                    extracted = self.root / f"ext-{name}"
                    with zipfile.ZipFile(result) as archive:
                        manifest = json.loads(archive.read("native_manifest.json"))
                        archive.extractall(extracted)
                    self.assertEqual(manifest["ladder_bot_id"], bot_id)
                    self.assertEqual(manifest["race"], race)
                    self.assertEqual(manifest["policy"], exp_policy)
                    self.assertIs(manifest.get("cheese_mode", False), exp_cheese)
                    self.assertEqual(manifest.get("cheese_profile"), exp_prof)
                    entry = extracted / name
                    entry.chmod(0o755)
                    preview = json.loads(
                        subprocess.check_output(
                            [entry, "--dry-run"], text=True, timeout=5
                        )
                    )
                    self.assertEqual(preview["status"], "DRY_RUN_OK")
                    self.assertEqual(preview["policy"], exp_policy)
                    launched = subprocess.run(
                        [entry, "--GamePort", "5002"],
                        check=False,
                        capture_output=True,
                        text=True,
                        timeout=5,
                    )
                    self.assertEqual(launched.returncode, 19)
                    argv = launched.stdout.splitlines()
                    for flag in exp_policy:
                        self.assertIn(f"--{flag.replace('_', '-')}", argv)

            # Mutual exclusion and bad-slot rejections
            for bad_kwargs in (
                {"ladder_bot_id": 1505, "gas": True, "expand": True, "macro_greed": True, "rush_goal": True},
                {"ladder_bot_id": 1505, "gas": True, "expand": True, "macro_greed": True, "timing_attack": True},
                {"ladder_bot_id": 1458, "gas": True, "expand": True, "macro_greed": True},
                {"ladder_bot_id": 1505, "gas": False, "expand": True, "macro_greed": True},
                {"ladder_bot_id": 1459, "gas": True, "expand": True, "timing_attack": True},
                {"ladder_bot_id": 1518, "gas": True, "expand": True, "timing_attack": True},
                {"ladder_bot_id": 1518, "gas": True, "expand": True, "support_tech": True, "rush_goal": True},
                {"ladder_bot_id": 1521, "gas": True, "expand": True, "wait_for_support": True, "rush_goal": True},
                {"ladder_bot_id": 1602, "gas": False, "expand": True, "timing_attack": True},
            ):
                with self.subTest(bad_kwargs=bad_kwargs), self.assertRaises(ValueError):
                    native_archive.build_archive(
                        self.binary, None, self.output / "bad", **bad_kwargs
                    )

    def test_explicit_zc_profile_binds_manager_launcher_to_twelve_pool(self):
        self.config.update(
            BotName="Mothman-Z", BotRace="Zerg", BotPath="bots/Mothman-Z.rkt"
        )
        self.write_profile()
        profile = "zvp-12pool-ling-flood"
        with patch.object(
            native_archive, "load_binary", return_value=self.binary.read_bytes()
        ):
            result = native_archive.build_archive(
                self.binary,
                self.source,
                self.output,
                name="Mothman-ZC",
                gas=True,
                expand=True,
                cheese_profile=profile,
            )
        self.assertEqual(result.name, "Mothman-ZC.zip")
        config = {
            "BotName": "Mothman-ZC",
            "BotPath": "Mothman-ZC",
            "BotRace": "Zerg",
            "CheeseMode": True,
            "CheeseProfile": profile,
        }
        extracted = self.root / "zc"
        with zipfile.ZipFile(result) as archive:
            for member in native_archive.CONFIG_NAMES:
                self.assertEqual(json.loads(archive.read(member)), config)
            manifest = json.loads(archive.read("native_manifest.json"))
            archive.extractall(extracted)
        self.assertEqual(manifest["profile_archive_config"], self.config)
        self.assertEqual(manifest["name"], "Mothman-ZC")
        self.assertEqual(manifest["race"], "Zerg")
        self.assertIs(manifest["cheese_mode"], True)
        self.assertEqual(manifest["cheese_profile"], profile)
        self.assertEqual(
            manifest["policy"], {"gas": True, "expand": True, "twelve_pool": True}
        )

        entry = extracted / "Mothman-ZC"
        entry.chmod(0o755)
        run = subprocess.run(
            [entry, "--dry-run"], check=True, capture_output=True, text=True, timeout=5
        )
        preview = json.loads(run.stdout)
        self.assertEqual(preview["bot_name"], manifest["name"])
        self.assertEqual(preview["resolved_race"], manifest["race"])
        self.assertIs(preview["started_as_random"], False)
        for key in ("cheese_mode", "cheese_profile", "policy", "caps"):
            self.assertEqual(preview[key], manifest[key])

        manager_args = ["--GamePort", "5002", "--OpponentId", "opaque id"]
        run = subprocess.run(
            [entry, *manager_args],
            check=False,
            capture_output=True,
            text=True,
            timeout=5,
        )
        self.assertEqual(run.returncode, 19, run.stderr)
        self.assertEqual(
            run.stdout.splitlines(),
            [
                str(extracted),
                "--race",
                "Zerg",
                "--caps",
                "540.0",
                "260.0",
                "900.0",
                "--gas",
                "--expand",
                "--twelve-pool",
                *manager_args,
            ],
        )

    def test_cheese_requires_explicit_supported_profile_and_flags(self):
        common = {
            "name": "Mothman-ZC",
            "gas": True,
            "expand": True,
            "cheese_profile": "zvp-12pool-ling-flood",
        }
        self.config.update(BotName="Mothman-Z", BotRace="Zerg")
        self.write_profile()
        for overrides in (
            {"name": None},
            {"name": "Mothman-Z2"},
            {"name": "Mothman-XC"},
            {"name": "Mothman-PC"},
            {"name": "Mothman-TC"},
            {"cheese_profile": None},
            {"cheese_profile": "auto"},
            {"cheese_profile": "zvz-12pool-proxy-spine"},
            {"gas": False},
            {"expand": False},
        ):
            with self.subTest(overrides=overrides), self.assertRaises(ValueError):
                native_archive.build_archive(
                    self.binary, self.source, self.output, **(common | overrides)
                )
        for source_name, race in (
            ("Mothman-X", "Random"),
            ("Mothman-Z2", "Zerg"),
            ("Mothman-Z", "Terran"),
        ):
            with self.subTest(source_name=source_name, race=race):
                self.config.update(BotName=source_name, BotRace=race)
                self.write_profile()
                with self.assertRaises(ValueError):
                    native_archive.build_archive(
                        self.binary, self.source, self.output, **common
                    )
        self.assertFalse(self.output.exists())

    def test_auto_cheese_profile_is_explicit_and_uses_only_its_matching_base_profile(
        self,
    ):
        with (
            patch.object(
                native_archive, "load_binary", return_value=self.binary.read_bytes()
            ),
            patch.object(
                native_archive, "load_caps", return_value=("pro", ("540", "260", "900"))
            ),
        ):
            name = "Mothman-XC"
            self.write_profile()
            options = {
                "name": name,
                "gas": True,
                "expand": True,
                "cheese_profile": "auto",
            }
            for overrides in (
                {"gas": False},
                {"expand": False},
                {"name": "Mothman-X2"},
                {"cheese_profile": None},
                {"cheese_profile": native_archive.CHEESE_PROFILE},
            ):
                with self.subTest(overrides=overrides), self.assertRaises(ValueError):
                    native_archive.build_archive(
                        self.binary, self.source, self.output, **(options | overrides)
                    )
            result = native_archive.build_archive(
                self.binary, self.source, self.output, **options
            )
            extracted = self.root / name
            with zipfile.ZipFile(result) as archive:
                manifest = json.loads(archive.read("native_manifest.json"))
                config = json.loads(archive.read("config.json"))
                archive.extractall(extracted)
            self.assertEqual(
                manifest["policy"], {"gas": True, "expand": True, "auto_opening": True}
            )
            self.assertEqual(manifest["cheese_profile"], "auto")
            self.assertNotIn("ladder_bot_id", manifest)
            self.assertEqual(
                config,
                {
                    "BotName": name,
                    "BotRace": "Random",
                    "BotPath": name,
                    "CheeseMode": True,
                    "CheeseProfile": "auto",
                },
            )
            entry = extracted / name
            entry.chmod(0o755)
            launched = subprocess.run(
                [entry, "--GamePort", "5002"],
                check=False,
                capture_output=True,
                text=True,
                timeout=5,
            )
            self.assertEqual(launched.returncode, 19)
            self.assertIn("--auto-opening", launched.stdout.splitlines())
            self.assertNotIn("--twelve-pool", launched.stdout.splitlines())
            self.config.update(BotName="Mothman-Z", BotRace="Zerg")
            self.write_profile()
            with self.assertRaisesRegex(ValueError, "must match the source profile"):
                native_archive.build_archive(
                    self.binary, self.source, self.output, **options
                )

    def test_rejects_caps_that_cannot_be_selected_for_random(self):
        source = self.root / "fairplay-types.rkt"
        original = native_archive.FAIRPLAY_SOURCE.read_text()
        source.write_text(
            original.replace(
                "[apm-cap 540.0]", "[apm-cap (if (eq? race 'Zerg) 600.0 540.0)]"
            )
        )
        with self.assertRaisesRegex(ValueError, "caps are ambiguous"):
            native_archive.load_caps(source, "Random")
        self.assertEqual(
            native_archive.load_caps(source, "Zerg")[1], ("600.0", "260.0", "900.0")
        )

    def test_rush_aliases_preserve_race_and_pin_launcher_policy(self):
        races = {"Z": "Zerg", "T": "Terran", "P": "Protoss", "X": "Random"}
        with (
            patch.object(
                native_archive, "load_binary", return_value=self.binary.read_bytes()
            ),
            patch.object(
                native_archive,
                "load_caps",
                return_value=("pro", ("540", "260", "900")),
            ) as load_caps,
        ):
            for suffix, race in races.items():
                with self.subTest(race=race):
                    base = f"Mothman-{suffix}"
                    name = f"{base}R"
                    self.config.update(BotName=base, BotRace=race)
                    self.write_profile()
                    result = native_archive.build_archive(
                        self.binary,
                        self.source,
                        self.output,
                        name=name,
                        rush_goal=True,
                        gas=True,
                        expand=True,
                    )
                    load_caps.assert_called_with(native_archive.FAIRPLAY_SOURCE, race)
                    self.assertEqual(result.name, f"{name}.zip")
                    extracted = self.root / name
                    with zipfile.ZipFile(result) as archive:
                        self.assertNotIn(base, archive.namelist())
                        config = {
                            "BotName": name,
                            "BotPath": name,
                            "BotRace": race,
                            "CheeseMode": True,
                            "CheeseProfile": "rush-goal",
                        }
                        for member in native_archive.CONFIG_NAMES:
                            self.assertEqual(json.loads(archive.read(member)), config)
                        manifest = json.loads(archive.read("native_manifest.json"))
                        archive.extractall(extracted)
                    self.assertNotIn("ladder_bot_id", manifest)
                    self.assertEqual(manifest["profile_archive_config"], self.config)
                    self.assertEqual(manifest["cheese_profile"], "rush-goal")
                    self.assertIs(manifest["cheese_mode"], True)
                    self.assertEqual(
                        manifest["policy"],
                        {"rush_goal": True, "gas": True, "expand": True},
                    )
                    entry = extracted / name
                    entry.chmod(0o755)
                    preview = subprocess.run(
                        [entry, "--dry-run"], check=True, capture_output=True, timeout=5
                    )
                    report = json.loads(preview.stdout)
                    self.assertEqual(report["bot_name"], name)
                    self.assertEqual(report["resolved_race"], race)
                    self.assertIs(report["started_as_random"], race == "Random")
                    self.assertNotIn("ladder_bot_id", report)
                    for key in ("cheese_mode", "cheese_profile", "policy", "caps"):
                        self.assertEqual(report[key], manifest[key])
                    manager_args = ["--GamePort", "5002", "--OpponentId", "opaque id"]
                    run = subprocess.run(
                        [entry, *manager_args],
                        check=False,
                        capture_output=True,
                        text=True,
                        timeout=5,
                    )
                    self.assertEqual(run.returncode, 19, run.stderr)
                    self.assertEqual(
                        run.stdout.splitlines(),
                        [
                            str(extracted),
                            "--race",
                            race,
                            "--caps",
                            "540.0",
                            "260.0",
                            "900.0",
                            "--rush-goal",
                            "--gas",
                            "--expand",
                            *manager_args,
                        ],
                    )

    def test_rush_requires_matching_base_and_only_rush_policy_flags(self):
        self.write_profile()
        options = {
            "name": "Mothman-XR",
            "rush_goal": True,
            "gas": True,
            "expand": True,
        }
        for overrides in (
            {"name": None},
            {"name": "Mothman-X"},
            {"name": "Mothman-X2"},
            {"name": "Mothman-ZR"},
            {"rush_goal": False},
            {"gas": False},
            {"expand": False},
            {"cheese_profile": "auto"},
            {"support_tech": True},
            {"wait_for_support": True},
            {"name": None, "ladder_bot_id": 1461},
        ):
            with self.subTest(overrides=overrides), self.assertRaises(ValueError):
                native_archive.build_archive(
                    self.binary, self.source, self.output, **(options | overrides)
                )
        self.config["BotName"] = "Mothman-X2"
        self.write_profile()
        with self.assertRaisesRegex(ValueError, "require their matching explicit name"):
            native_archive.build_archive(
                self.binary, self.source, self.output, **options
            )
        self.assertFalse(self.output.exists())

    def test_rejects_non_native_or_dynamic_binary(self):
        with self.assertRaises(subprocess.CalledProcessError):
            native_archive.load_binary(self.binary)
        with self.assertRaisesRegex(ValueError, "self-contained"):
            native_archive.load_binary(Path(shutil.which("readelf")))


if __name__ == "__main__":
    unittest.main()
