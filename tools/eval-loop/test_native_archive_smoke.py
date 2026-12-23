import hashlib
import json
import stat
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from native_archive_smoke import extract_archive, smoke
from native_duel import run_duel


class NativeArchiveSmokeTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.archive = self.root / "Mothman-X.zip"
        self.host = self.root / "host"
        self.host.write_bytes(b"host")
        self.host.chmod(0o755)
        self.map_path = self.root / "Fixture.SC2Map"
        self.map_path.write_bytes(b"map")
        self.binary = b"frozen matchplay"
        self.manifest = {
            "format_version": 1,
            "race": "Random",
            "name": "Mothman-X",
            "matchplay_sha256": hashlib.sha256(self.binary).hexdigest(),
            "caps": {"apm": 541.5, "epm": 260, "burst_apm": 900},
        }

    def write_archive(self, *, unexpected=None, binary=None):
        name, race = self.manifest["name"], self.manifest["race"]
        config = {"BotName": name, "BotRace": race, "BotPath": name}
        if name == "Mothman-ZC":
            config.update(CheeseMode=True, CheeseProfile="zvp-12pool-ling-flood")
        if name == "Mothman-XC":
            config.update(CheeseMode=True, CheeseProfile="auto")
        members = {
            name: b'#!/bin/sh\nexec ./matchplay "$@"\n',
            "matchplay": self.binary if binary is None else binary,
            "config.json": json.dumps(config).encode(),
            "bot_config.json": json.dumps(config).encode(),
            "native_manifest.json": json.dumps(self.manifest).encode(),
        }
        if unexpected:
            members[unexpected] = b"extra"
        with zipfile.ZipFile(self.archive, "w") as archive:
            for member, data in members.items():
                mode = 0o755 if member in (name, "matchplay") else 0o644
                info = zipfile.ZipInfo(member)
                info.external_attr = (stat.S_IFREG | mode) << 16
                archive.writestr(info, data)
        return hashlib.sha256(self.archive.read_bytes()).hexdigest()

    def test_extracts_named_v2_alias_and_requires_exact_race_and_case(self):
        self.manifest.update(name="Mothman-X2", race="Terran")
        with self.assertRaisesRegex(ValueError, "disagrees with its entry point"):
            extract_archive(self.archive, self.write_archive(), self.root)
        for name in ("mothman-X2", "Mothman-XC"):
            with self.subTest(name=name):
                self.manifest.update(name=name, race="Random")
                with self.assertRaisesRegex(ValueError, "supported archive entry"):
                    extract_archive(self.archive, self.write_archive(), self.root)

        self.manifest["name"] = "Mothman-X2"
        entry, manifest = extract_archive(self.archive, self.write_archive(), self.root)
        self.assertEqual(entry.name, "Mothman-X2")
        self.assertEqual(manifest, self.manifest)

    def test_rejects_outer_hash_member_injection_and_guest_payload_changes(self):
        expected = self.write_archive()
        with self.assertRaisesRegex(ValueError, "frozen digest"):
            extract_archive(self.archive, "0" * 64, self.root)
        self.assertEqual(
            expected, hashlib.sha256(self.archive.read_bytes()).hexdigest()
        )

        for unexpected in ("../outside", "/absolute"):
            digest = self.write_archive(unexpected=unexpected)
            with self.assertRaisesRegex(ValueError, "unexpected archive members"):
                extract_archive(self.archive, digest, self.root)
        digest = self.write_archive(binary=b"different binary")
        with self.assertRaisesRegex(ValueError, "archive manifest"):
            extract_archive(self.archive, digest, self.root)
        self.assertFalse((self.root / "matchplay").exists())

    def test_auto_archive_requires_explicit_binding_and_correct_profile(self):
        self.manifest.update(
            name="Mothman-XC",
            cheese_profile="auto",
            cheese_mode=True,
            policy={"gas": True, "expand": True, "auto_opening": True},
        )
        digest = self.write_archive()
        for opts in (
            {},
            {"experimental_12_pool": True},
            {"experimental_12_pool": True, "automatic": True},
        ):
            with self.assertRaises(ValueError):
                extract_archive(self.archive, digest, self.root, **opts)
        self.manifest.update(cheese_profile="zvp-12pool-ling-flood")
        with self.assertRaisesRegex(ValueError, "automatic XC"):
            extract_archive(
                self.archive, self.write_archive(), self.root, automatic=True
            )
        self.manifest.update(cheese_profile="auto")
        entry, _ = extract_archive(
            self.archive, self.write_archive(), self.root, automatic=True
        )
        self.assertEqual(entry.name, "Mothman-XC")

    def test_passes_read_only_archive_to_duel_and_records_both_players(self):
        self.manifest["policy"] = {"gas": True, "expand": True}
        digest = self.write_archive()
        loop_limit = 4096
        timeout = 240
        guest_policy = self.manifest["policy"].copy()

        def launch(command, **kwargs):
            self.assertIn("--pull=never", command)
            self.assertEqual(command[command.index("--network") + 1], "none")
            entrypoint = command.index("/bot-archive/Mothman-X")
            self.assertEqual(
                command[entrypoint + 1 : entrypoint + 4],
                ["", str(loop_limit), "--caps"],
            )
            self.assertEqual(kwargs["timeout"], timeout)
            mount = next(item for item in command if item.endswith(":/bot-archive:ro"))
            self.assertEqual(
                (Path(mount.split(":")[0]) / "matchplay").read_bytes(), self.binary
            )
            archive_line = next(
                line
                for line in command[command.index("-c") + 1].splitlines()
                if "--OpponentId local-smoke" in line
            )
            self.assertIn(
                '--GamePort 5002 --StartPort "$start_port" --LadderServer 127.0.0.1',
                archive_line,
            )
            self.assertIn('--loop-limit "$archive_loop_limit"', archive_line)
            self.assertNotIn("--race", archive_line)
            self.assertNotIn("--caps", archive_line)
            self.assertNotIn("--gas", command)
            self.assertNotIn("--expand", command)
            common = {
                "result": "Limit",
                "end_tick": loop_limit,
                "loop_limit": loop_limit,
                "gas": False,
                "expand": False,
                "cohesion": False,
                "stats": {},
                "checkpoints": [],
            }
            host = {
                **common,
                "caps": [540, 260, 900],
                "player_id": 1,
                "requested": "Terran",
                "race": "Terran",
                "mode": "host",
                "seed": 789,
            }
            guest = {
                **common,
                **guest_policy,
                "caps": list(self.manifest["caps"].values()),
                "player_id": 2,
                "requested": "Random",
                "race": "Zerg",
                "mode": "join",
            }
            return subprocess.CompletedProcess(
                command, 0, stdout=f"{json.dumps(host)}\n{json.dumps(guest)}\n"
            )

        with patch("native_duel.subprocess.run", side_effect=launch) as execute:
            report = smoke(
                self.host,
                self.map_path,
                self.archive,
                digest,
                loop_limit=loop_limit,
                timeout=timeout,
            )
            execute.assert_called_once()
            guest_policy["expand"] = False
            with self.assertRaisesRegex(ValueError, "join report does not match"):
                smoke(
                    self.host,
                    self.map_path,
                    self.archive,
                    digest,
                    loop_limit=loop_limit,
                    timeout=timeout,
                )
        self.assertEqual(report["archive_sha256"], digest)
        self.assertEqual(
            report["guest"]["binary_sha256"], self.manifest["matchplay_sha256"]
        )
        self.assertEqual(report["guest"]["race"], "Zerg")
        self.assertTrue(report["guest"]["gas"])
        self.assertFalse(report["host"]["gas"])
        self.assertEqual(
            report["host"]["opponent_binary_sha256"], report["guest"]["binary_sha256"]
        )
        self.assertFalse(list(self.root.glob(".native-smoke-*")))

    def test_rejects_malformed_archive_policy_before_extracting(self):
        for policy in (
            None,
            {"gas": True},
            {"gas": 1, "expand": False},
            {"gas": True, "expand": False, "cohesion": True},
            {"gas": False, "expand": True, "support_tech": True},
            {"gas": False, "expand": True, "wait_for_support": True},
            {"gas": True, "expand": True, "wait_for_support": False},
            {
                "gas": True,
                "expand": True,
                "wait_for_support": True,
                "auto_opening": True,
            },
        ):
            with self.subTest(policy=policy):
                self.manifest["policy"] = policy
                digest = self.write_archive()
                with self.assertRaisesRegex(ValueError, "invalid archive policy"):
                    extract_archive(self.archive, digest, self.root)
                self.assertFalse((self.root / "matchplay").exists())

    def test_accepts_support_tech_on_standard_random_archive(self):
        self.manifest["policy"] = {
            "gas": True,
            "expand": False,
            "support_tech": True,
            "wait_for_support": True,
        }
        entry, manifest = extract_archive(self.archive, self.write_archive(), self.root)
        self.assertEqual(entry.name, "Mothman-X")
        self.assertEqual(manifest["policy"], self.manifest["policy"])

    def test_requires_explicit_12_pool_archive_and_matching_profile(self):
        with self.assertRaisesRegex(ValueError, "supported archive entry"):
            extract_archive(
                self.archive, self.write_archive(), self.root, experimental_12_pool=True
            )
        self.manifest.update(
            name="Mothman-ZC",
            race="Zerg",
            cheese_mode=True,
            cheese_profile="zvp-12pool-ling-flood",
            policy={"gas": True, "expand": True, "twelve_pool": True},
        )
        with self.assertRaisesRegex(ValueError, "supported archive entry"):
            extract_archive(self.archive, self.write_archive(), self.root)
        with self.subTest("missing profile"):
            self.manifest["cheese_profile"] = "unknown"
            with self.assertRaisesRegex(
                ValueError, "missing the experimental 12 Pool profile"
            ):
                extract_archive(
                    self.archive,
                    self.write_archive(),
                    self.root,
                    experimental_12_pool=True,
                )
        with self.subTest("standard policy"):
            self.manifest["cheese_profile"] = "zvp-12pool-ling-flood"
            del self.manifest["policy"]["twelve_pool"]
            with self.assertRaisesRegex(
                ValueError, "missing the experimental 12 Pool profile"
            ):
                extract_archive(
                    self.archive,
                    self.write_archive(),
                    self.root,
                    experimental_12_pool=True,
                )
        self.assertFalse((self.root / "matchplay").exists())

    def test_verifies_12_pool_actions_against_protoss(self):
        self.manifest.update(
            name="Mothman-ZC",
            race="Zerg",
            cheese_mode=True,
            cheese_profile="zvp-12pool-ling-flood",
            policy={"gas": True, "expand": True, "twelve_pool": True},
        )
        digest = self.write_archive()
        pool = {"tick": 372, "food_used": 12, "live_drones": 12}
        launch = {"tick": 2316, "live_lings": 10, "ordered_lings": 9}

        def check(stats, *, flag=True):
            host = {"race": "Protoss", "result": "Limit", "end_tick": 4096}
            guest = {
                "race": "Zerg",
                "twelve_pool": flag,
                "result": "Limit",
                "end_tick": 4096,
                "binary_sha256": self.manifest["matchplay_sha256"],
                "stats": stats,
            }
            with patch(
                "native_archive_smoke.run_duel",
                return_value={"host": host, "guest": guest},
            ) as duel:
                report = smoke(
                    self.host,
                    self.map_path,
                    self.archive,
                    digest,
                    experimental_12_pool=True,
                )
                kwargs = duel.call_args.kwargs
                self.assertEqual(kwargs["guest_archive_entry"].name, "Mothman-ZC")
                self.assertEqual(kwargs["host_race"], "Protoss")
                self.assertEqual(kwargs["guest_race"], "Zerg")
                self.assertEqual(kwargs["loop_limit"], 4096)
                self.assertEqual(
                    kwargs["guest_archive_policy"], self.manifest["policy"]
                )
                return report["twelve_pool_evidence"]

        stats = {"pool_order": pool, "cheese_launch": launch}
        self.assertEqual(check(stats), {"pool_order": pool, "wave_launch": launch})
        with self.assertRaisesRegex(ValueError, "experimental 12 Pool guest"):
            check(stats, flag=False)
        with self.assertRaisesRegex(ValueError, "accepted Spawning Pool order"):
            check(dict(stats, pool_order=dict(pool, food_used=16)))
        with self.assertRaisesRegex(ValueError, "accepted Zergling wave launch"):
            check({"pool_order": pool})
        with self.assertRaisesRegex(ValueError, "accepted Zergling wave launch"):
            check(dict(stats, cheese_launch=dict(launch, tick=pool["tick"])))

    def test_requires_replay_and_explicit_terminal_economy_review(self):
        digest = self.write_archive()
        args = (self.host, self.map_path, self.archive, digest)
        with patch("native_archive_smoke.run_duel") as run:
            with self.assertRaisesRegex(ValueError, "requires a replay"):
                smoke(*args, terminal=True)
            with self.assertRaisesRegex(ValueError, "requires terminal"):
                smoke(*args, require_economy=True)
            with self.assertRaisesRegex(ValueError, "requires gas and expansion"):
                smoke(
                    *args,
                    terminal=True,
                    require_economy=True,
                    replay=self.root / "terminal.SC2Replay",
                )
            run.assert_not_called()

    def test_terminal_checks_managed_duel_against_replay(self):
        self.manifest["policy"] = {"gas": True, "expand": True}
        digest = self.write_archive()
        game = {
            "bases": {"1": ["T"], "2": ["Z"]},
            "names": ["Host", "Guest"],
            "result": [2, 1],
            "end": 8020,
            "patch": "test",
            "map": "Fixture",
            "kills": [],
            "buildings": [
                (2400, 2, "Extractor", 0, 0, 2461, None),
                (4500, 2, "Hatchery", 0, 0, 5001, None),
            ],
            "born": [(3001, 2, "Roach")],
        }

        def launch(command, **_kwargs):
            entrypoint = command.index("/bot-archive/Mothman-X")
            self.assertEqual(command[entrypoint + 2], "26880")
            capture = next(item for item in command if item.endswith(":/captures:rw"))
            (Path(capture.split(":")[0]) / "match.SC2Replay").write_bytes(
                b"MPQ fixture"
            )
            host_result, guest_result = outcomes
            common = {
                "loop_limit": 26880,
                "end_tick": 26880 if host_result == "Limit" else game["end"],
                "cohesion": False,
                "stats": dict.fromkeys(
                    (
                        "first_contact",
                        "army_orders",
                        "charged_events",
                        "rejected",
                        "delayed_errors",
                    ),
                    0,
                ),
                "checkpoints": [],
                "player_results": [
                    {"player_id": 1, "outcome": host_result},
                    {"player_id": 2, "outcome": guest_result},
                ],
            }
            host = {
                **common,
                "result": host_result,
                "gas": False,
                "expand": False,
                "caps": [540, 260, 900],
                "player_id": 1,
                "requested": "Terran",
                "race": "Terran",
                "mode": "host",
                "seed": 789,
            }
            guest = {
                **common,
                **self.manifest["policy"],
                "stats": {
                    **common["stats"],
                    "first_gas_income": 2500,
                    "first_advanced": 3004,
                    "expansion_complete": 5004,
                },
                "result": guest_result,
                "caps": list(self.manifest["caps"].values()),
                "player_id": 2,
                "requested": "Random",
                "race": "Zerg",
                "mode": "join",
            }
            return subprocess.CompletedProcess(
                command, 0, stdout=f"{json.dumps(host)}\n{json.dumps(guest)}\n"
            )

        def run(name):
            return smoke(
                self.host,
                self.map_path,
                self.archive,
                digest,
                terminal=True,
                require_economy=True,
                replay=self.root / f"{name}.SC2Replay",
            )

        with (
            patch("native_duel.subprocess.run", side_effect=launch),
            patch("native_match_review.parse_losses", return_value=game),
            patch("assault_study.parse_losses", return_value=game),
            patch("duel_review.lobby_seed", return_value=123),
        ):
            outcomes = ("Defeat", "Victory")
            result = run("terminal")
            game["result"] = [1, 2]
            with self.assertRaisesRegex(ValueError, "replay and native match disagree"):
                run("mismatch")
            outcomes = ("Limit", "Limit")
            with self.assertRaisesRegex(ValueError, "loop limit before a result"):
                run("limited")

        self.assertEqual(result["replay_review"]["host"]["result"], "Defeat")
        self.assertEqual(result["replay_review"]["guest"]["result"], "Victory")
        self.assertEqual(result["replay_review"]["through"], 8020)
        self.assertEqual(result["replay_review"]["guest"]["economy"]["born"], 3001)

    def test_rejects_archive_entry_with_ambiguous_binary_override(self):
        digest = self.write_archive()
        entry, _ = extract_archive(self.archive, digest, self.root)
        for name in ("config.json", "bot_config.json", "native_manifest.json"):
            self.assertEqual((entry.parent / name).stat().st_mode & 0o777, 0o644)
        with self.assertRaisesRegex(ValueError, "invalid archive guest settings"):
            run_duel(
                self.host,
                self.map_path,
                guest_binary=self.host,
                guest_archive_entry=entry,
                guest_archive_caps=(540, 260, 900),
            )


if __name__ == "__main__":
    unittest.main()
