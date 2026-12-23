import asyncio
import json
import subprocess
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

from native_opening import run_opening


class Launcher(unittest.TestCase):
    def test_frozen_mounts_and_options(self):
        # The test interpreter serves as an existing executable. Nothing is launched.
        import sys

        binary = Path(sys.executable)
        game_map = Path(__file__)
        with patch(
            "native_opening.subprocess.run",
            return_value=SimpleNamespace(stdout=json.dumps({"status": "verified"})),
        ) as run:
            result = run_opening(
                binary, game_map, "Terran", 456, [60, 30, 40], 90, 5, None, 2
            )
        command = run.call_args.args[0]
        self.assertEqual(command[-4:], ["--fronts", "5", "--active-site", "2"])
        self.assertEqual(command[command.index("--network") + 1], "none")
        self.assertEqual(
            [a for a in command if a.endswith(":ro")],
            [
                f"{binary}:/opening:ro",
                f"{game_map}:/root/StarCraftII/Maps/AcropolisAIE.SC2Map:ro",
            ],
        )
        self.assertEqual(len(result["binary_sha256"]), 64)

    def test_first_supply_uses_normal_starting_supply(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Random", 456, [60, 30, 40], 90)
        with patch(
            "native_opening.subprocess.run",
            return_value=SimpleNamespace(stdout=json.dumps({"status": "verified"})),
        ) as run:
            run_opening(*args, first_supply=True)
            self.assertEqual(run.call_args.args[0][-1], "--first-supply")
            with self.assertRaises(ValueError):
                run_opening(*args, first_supply=True, fronts=1)
            with self.assertRaises(ValueError):
                run_opening(*args, recover_workers=True)
            self.assertEqual(run.call_count, 1)
            run_opening(
                *args, first_supply=True, recover_workers=True, observe_until=1400
            )
            self.assertIn("--recover-workers", run.call_args.args[0])
            self.assertIn("1400", run.call_args.args[0])

    def test_first_production_includes_supply_and_excludes_debug_spawns(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Zerg", 789, [60, 30, 40], 90)
        with patch(
            "native_opening.subprocess.run",
            return_value=SimpleNamespace(stdout=json.dumps({"status": "verified"})),
        ) as run:
            run_opening(*args, first_production=True, recover_workers=True)
            command = run.call_args.args[0]
            self.assertIn("--first-supply", command)
            self.assertIn("--first-production", command)
            self.assertIn("--recover-workers", command)
            with self.assertRaises(ValueError):
                run_opening(*args, first_production=True, fronts=1)
            self.assertEqual(run.call_count, 1)

    def test_first_army_requires_a_normal_opening(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Zerg", 456, [60, 30, 40], 90)
        with patch(
            "native_opening.subprocess.run",
            return_value=SimpleNamespace(stdout='{"status":"verified"}'),
        ) as run:
            run_opening(*args, first_army=True, recover_workers=True)
            command = run.call_args.args[0]
            for flag in (
                "--first-army",
                "--first-production",
                "--first-supply",
                "--recover-workers",
            ):
                self.assertIn(flag, command)
            for option in ({"fronts": 1}, {"formation": {}}, {"study": []}):
                with self.assertRaisesRegex(ValueError, "normal starting army"):
                    run_opening(*args, first_army=True, **option)
            self.assertEqual(run.call_count, 1)

    def test_timeout_cleans_only_named_game(self):
        import sys

        with (
            patch(
                "native_opening.subprocess.run",
                side_effect=[subprocess.TimeoutExpired("podman", 90), None],
            ) as run,
            self.assertRaises(subprocess.TimeoutExpired),
        ):
            run_opening(
                Path(sys.executable), Path(__file__), "Zerg", 456, [60, 30, 40], 90
            )
        command = run.call_args_list[0].args[0]
        self.assertEqual(
            run.call_args_list[1].args[0],
            ["podman", "rm", "--force", command[command.index("--name") + 1]],
        )

    def test_skirmish_alternative_is_forwarded_only_in_study_mode(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Terran", 456, [60, 30, 40], 90)
        study = [{"key": "fixture"}]
        with patch(
            "native_opening.subprocess.run",
            return_value=SimpleNamespace(stdout='{"trials":[]}'),
        ) as run:
            run_opening(*args, fronts=1, study=study)
            command = run.call_args.args[0]
            self.assertNotIn("--alternative", command)
            run_opening(*args, fronts=1, study=study, alternative="skirmish")
            command = run.call_args.args[0]
            study_index = command.index("--study")
            self.assertEqual(json.loads(command[study_index + 1]), study)
            self.assertEqual(
                command[study_index + 2 : study_index + 4],
                ["--alternative", "skirmish"],
            )
            with self.assertRaisesRegex(ValueError, "requires --study"):
                run_opening(*args, fronts=1, alternative="skirmish")
            with self.assertRaisesRegex(ValueError, "unsupported"):
                run_opening(*args, fronts=1, study=study, alternative="unrecognized")
            self.assertEqual(run.call_count, 2)


class Framing(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        try:
            from rust_dispatch import _Socket
        except ModuleNotFoundError as e:
            self.skipTest(str(e))
        self.child = SimpleNamespace(
            stdin=Mock(drain=AsyncMock()), stdout=asyncio.StreamReader()
        )
        self.ws = _Socket(self.child)

    async def test_reply_and_sequencing(self):
        with self.assertRaises(RuntimeError):
            await self.ws.receive_bytes(1)
        await self.ws.send_bytes(b"ab")
        self.child.stdin.write.assert_called_once_with(b"\x00\x00\x00\x02ab")
        with self.assertRaises(ValueError):
            await self.ws.send_bytes(b"cd")
        self.child.stdout.feed_data(b"\x00\x00\x00\x02ef")
        self.assertEqual(await self.ws.receive_bytes(1), b"ef")
        self.assertFalse(self.ws.pending)
        self.assertEqual(self.ws.calls, 1)

    async def test_partial_and_oversized_replies(self):
        await self.ws.send_bytes(b"a")
        self.child.stdout.feed_data(b"\xff" * 4)
        with self.assertRaises(RuntimeError):
            await self.ws.receive_bytes(1)
        self.child.stdout.feed_data(b"\x00\x00\x00\x02e")
        self.child.stdout.feed_eof()
        with self.assertRaises(asyncio.IncompleteReadError):
            await self.ws.receive_bytes(1)


class SecondArmyLauncher(unittest.TestCase):
    def test_second_army_forwards_prerequisites_for_every_race(self):
        import hashlib
        import sys

        game_map = Path(__file__)
        with patch(
            "native_opening.subprocess.run",
            return_value=SimpleNamespace(stdout='{"status":"verified"}'),
        ) as run:
            for race in ("Terran", "Protoss", "Zerg", "Random"):
                with self.subTest(race=race):
                    result = run_opening(
                        Path(sys.executable),
                        game_map,
                        race,
                        456,
                        [60, 30, 40],
                        90,
                        second_army=True,
                    )
                    command = run.call_args.args[0]
                    self.assertEqual(
                        command[-5:],
                        [
                            "--recover-workers",
                            "--first-supply",
                            "--first-production",
                            "--first-army",
                            "--second-army",
                        ],
                    )
                    self.assertIn(race, command)
                    self.assertEqual(result["map"], game_map.name)
                    self.assertEqual(
                        result["map_sha256"],
                        hashlib.sha256(game_map.read_bytes()).hexdigest(),
                    )

    def test_second_army_rejects_other_scenarios_before_launch(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Terran", 456, [60, 30, 40], 90)
        with patch("native_opening.subprocess.run") as run:
            for options in (
                {"observe_until": 400},
                {"fronts": 1},
                {"site": 1},
                {"active": 1},
                {"study": []},
                {"formation": {}},
                {"policy": "passive"},
                {"gap": 5},
                {"forces": (3, 3)},
            ):
                with (
                    self.subTest(options=options),
                    self.assertRaisesRegex(ValueError, "second army"),
                ):
                    run_opening(*args, second_army=True, **options)
            run.assert_not_called()

    def test_second_army_forwards_extended_raid_for_all_policies(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Terran", 456, [60, 30, 40], 90)
        with patch(
            "native_opening.subprocess.run", return_value=SimpleNamespace(stdout="{}")
        ) as run:
            for policy in ("assist", "defend", "passive"):
                run_opening(
                    *args, second_army=True, raid=[49, 1], policy=policy, approach=True
                )
                command = run.call_args.args[0]
                self.assertIn("--second-army", command)
                self.assertIn("--recover-workers", command)
                self.assertEqual(
                    command[command.index("--raid") + 1 :][:2], ["49", "1"]
                )
                self.assertIn("--approach", command)
                if policy != "defend":
                    self.assertEqual(command[-2:], ["--policy", policy])

    def test_forecast_supply_requires_second_army_and_is_opt_in(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Terran", 456, [60, 30, 40], 90)
        with patch(
            "native_opening.subprocess.run", return_value=SimpleNamespace(stdout="{}")
        ) as run:
            for raid in (None, [49, 1]):
                with self.subTest(raid=raid):
                    with self.assertRaisesRegex(ValueError, "requires --second-army"):
                        run_opening(*args, raid=raid, forecast_supply=True)
                    run_opening(*args, raid=raid, second_army=True)
                    self.assertNotIn("--forecast-supply", run.call_args.args[0])
                    run_opening(
                        *args, raid=raid, second_army=True, forecast_supply=True
                    )
                    command = run.call_args.args[0]
                    self.assertEqual(
                        command[command.index("--second-army") + 1], "--forecast-supply"
                    )
            self.assertEqual(run.call_count, 4)

    def test_deficit_response_requires_zerg_second_army_raid_and_shadow_models(self):
        import sys

        binary, arena = Path(sys.executable), Path(__file__)
        folder = Path("/tmp/staged models")
        options = {"second_army": True, "shadow_models": folder, "raid": [49, 1]}

        def launch(race="Zerg", **overrides):
            return run_opening(
                binary, arena, race, 456, [60, 30, 40], 90, **(options | overrides)
            )

        with (
            patch(
                "native_opening.verify_models", return_value={"neural": "a", "owm": "b"}
            ),
            patch(
                "native_opening.subprocess.run",
                return_value=SimpleNamespace(stdout='{"shadow":[{"tick":4}]}'),
            ) as run,
        ):
            for race, changed in (
                ("Terran", {}),
                ("Random", {}),
                ("Zerg", {"raid": None}),
                ("Zerg", {"second_army": False}),
                ("Zerg", {"shadow_models": None}),
            ):
                with (
                    self.subTest(race=race, changed=changed),
                    self.assertRaisesRegex(ValueError, "--respond-to-deficit requires"),
                ):
                    launch(race, respond_to_deficit=True, **changed)
            run.assert_not_called()
            launch()
            self.assertNotIn("--respond-to-deficit", run.call_args.args[0])
            launch(respond_to_deficit=True)
            self.assertEqual(run.call_args.args[0].count("--respond-to-deficit"), 1)

    def test_exact_raid_loop_validation_and_receipt(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Zerg", 456, [60, 30, 40], 90)
        options = {"raid": [49, 1], "second_army": True}
        with patch(
            "native_opening.subprocess.run",
            return_value=SimpleNamespace(stdout='{"raid_at":4096,"completed":4096}'),
        ) as run:
            for tick in (True, 4.0, 0, -4, 7, 4100):
                with (
                    self.subTest(tick=tick),
                    self.assertRaisesRegex(ValueError, "positive loop"),
                ):
                    run_opening(*args, **options, raid_at=tick)
            for override in (
                {"second_army": False},
                {"raid": None},
                {"forecast_supply": True},
                {"respond_to_deficit": True},
            ):
                with (
                    self.subTest(override=override),
                    self.assertRaisesRegex(ValueError, "--raid-at"),
                ):
                    run_opening(*args, **(options | override), raid_at=4096)
            with self.assertRaisesRegex(ValueError, "requires --race Zerg"):
                run_opening(*args[:2], "Random", *args[3:], **options, raid_at=4096)
            run.assert_not_called()

            self.assertEqual(
                run_opening(*args, **options, raid_at=4096)["completed"], 4096
            )
            command = run.call_args.args[0]
            i = command.index("--raid-at")
            self.assertEqual(command[i : i + 2], ["--raid-at", "4096"])
            with self.assertRaisesRegex(ValueError, "unexpected raid_at"):
                run_opening(*args, **options)

            for report in (
                {"completed": 4096},
                {"raid_at": 4096},
                {"raid_at": 4096, "completed": 4092},
                {"raid_at": 4096.0, "completed": 4096},
            ):
                run.return_value.stdout = json.dumps(report)
                with (
                    self.subTest(report=report),
                    self.assertRaisesRegex(ValueError, "exact --raid-at"),
                ):
                    run_opening(*args, **options, raid_at=4096)

    def test_pool_first_requires_queen_and_exact_clock_and_checks_report(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Zerg", 456, [60, 30, 40], 90)
        options = {"raid": [49, 1], "second_army": True, "queen": True, "raid_at": 4000}
        report = {
            "queen": {
                "kind": 126,
                "count": 1,
                "minerals": 150,
                "supply_halves": 4,
                "producer": 3,
                "accepted": 40,
                "observed": 44,
                "completed": 60,
            },
            "raid_at": 4000,
            "completed": 4000,
        }
        with patch(
            "native_opening.subprocess.run",
            return_value=SimpleNamespace(
                stdout=json.dumps({**report, "pool_first": True})
            ),
        ) as run:
            for missing in ({"queen": False}, {"raid_at": None}):
                with (
                    self.subTest(missing=missing),
                    self.assertRaisesRegex(ValueError, "--pool-first requires"),
                ):
                    run_opening(*args, **(options | missing), pool_first=True)
            run.assert_not_called()
            self.assertIs(
                run_opening(*args, **options, pool_first=True)["pool_first"], True
            )
            self.assertEqual(run.call_args.args[0].count("--pool-first"), 1)
            with self.assertRaisesRegex(ValueError, "unexpected pool_first"):
                run_opening(*args, **options)
            for invalid in (
                report,
                {**report, "pool_first": 1},
                {**report, "pool_first": False},
            ):
                run.return_value.stdout = json.dumps(invalid)
                with (
                    self.subTest(invalid=invalid),
                    self.assertRaisesRegex(ValueError, "pool_first true"),
                ):
                    run_opening(*args, **options, pool_first=True)

    def test_queen_and_contact_assist_prerequisites(self):
        import sys

        with patch("native_opening.subprocess.run") as run:
            for race, options, message in (
                (
                    "Random",
                    {"queen": True, "second_army": True, "raid": [49, 1]},
                    "--queen requires",
                ),
                ("Zerg", {"queen": True, "raid": [49, 1]}, "--queen requires"),
                ("Zerg", {"queen": True, "second_army": True}, "--queen requires"),
                (
                    "Zerg",
                    {
                        "queen": True,
                        "second_army": True,
                        "raid": [49, 1],
                        "forecast_supply": True,
                    },
                    "--queen excludes",
                ),
                (
                    "Zerg",
                    {
                        "queen": True,
                        "second_army": True,
                        "raid": [49, 1],
                        "respond_to_deficit": True,
                    },
                    "--queen excludes",
                ),
                (
                    "Zerg",
                    {"contact_assist": True, "raid": [49, 1]},
                    "--contact-assist requires",
                ),
                (
                    "Zerg",
                    {"contact_assist": True, "policy": "assist"},
                    "--contact-assist requires",
                ),
            ):
                with (
                    self.subTest(options=options),
                    self.assertRaisesRegex(ValueError, message),
                ):
                    run_opening(
                        Path(sys.executable),
                        Path(__file__),
                        race,
                        456,
                        [60, 30, 40],
                        90,
                        **options,
                    )
            run.assert_not_called()

    def test_queen_and_contact_assist_can_share_a_shadow_raid(self):
        import sys

        queen = {
            "kind": 126,
            "count": 1,
            "minerals": 150,
            "supply_halves": 4,
            "producer": 3,
            "accepted": 40,
            "observed": 44,
            "completed": 60,
        }
        report = {
            "queen": queen,
            "contact_assist": True,
            "shadow": [{"tick": 4}],
            "raid_at": 4000,
            "completed": 4000,
        }
        args = (Path(sys.executable), Path(__file__), "Zerg", 456, [60, 30, 40], 90)
        options = {
            "raid": [49, 1],
            "second_army": True,
            "policy": "assist",
            "queen": True,
            "contact_assist": True,
            "raid_at": 4000,
            "shadow_models": Path("/tmp/staged models"),
        }
        with (
            patch(
                "native_opening.verify_models", return_value={"neural": "a", "owm": "b"}
            ),
            patch(
                "native_opening.subprocess.run",
                return_value=SimpleNamespace(stdout=json.dumps(report)),
            ) as run,
        ):
            result = run_opening(*args, **options)
            for flag in ("--queen", "--contact-assist", "--shadow-models"):
                self.assertEqual(run.call_args.args[0].count(flag), 1)
            self.assertEqual(result["queen"], queen)
            self.assertIs(result["contact_assist"], True)

            for invalid, message in (
                ({**report, "queen": {"kind": 49}}, "Queen production"),
                ({**report, "queen": {**queen, "observed": "44"}}, "Queen production"),
                ({**report, "contact_assist": 1}, "contact_assist true"),
                (
                    {"queen": queen, "raid_at": 4000, "completed": 4000},
                    "contact_assist true",
                ),
            ):
                run.return_value.stdout = json.dumps(invalid)
                with (
                    self.subTest(invalid=invalid),
                    self.assertRaisesRegex(ValueError, message),
                ):
                    run_opening(*args, **options)

            for key, option in (
                ("queen", "queen"),
                ("contact_assist", "contact_assist"),
            ):
                run.return_value.stdout = json.dumps(report)
                with self.assertRaisesRegex(ValueError, f"unexpected {key} report"):
                    run_opening(*args, **(options | {option: False}))

    def test_shadow_models_mount_only_verified_payloads(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Terran", 456, [60, 30, 40], 90)
        folder = Path("/tmp/staged models")
        digests = {"neural": "a" * 64, "owm": "b" * 64}
        with (
            patch("native_opening.verify_models", return_value=digests) as verify,
            patch(
                "native_opening.subprocess.run",
                return_value=SimpleNamespace(stdout='{"shadow":[{"tick":4}]}'),
            ) as run,
        ):
            with self.assertRaisesRegex(ValueError, "requires --second-army"):
                run_opening(*args, shadow_models=folder)
            with self.assertRaisesRegex(ValueError, "cannot contain colons"):
                run_opening(
                    *args, second_army=True, shadow_models=Path("/tmp/bad:path")
                )
            run.assert_not_called()
            result = run_opening(
                *args, second_army=True, raid=[49, 1], shadow_models=folder
            )
            command = run.call_args.args[0]
            self.assertEqual(command.count("--shadow-models"), 1)
            self.assertEqual(command[command.index("--shadow-models") + 1], "--raid")
            self.assertEqual(
                [arg for arg in command if arg.startswith(str(folder))],
                [
                    f"{folder}/neural.bin:/neural.bin:ro",
                    f"{folder}/owm.bin:/owm.bin:ro",
                ],
            )
            self.assertEqual(verify.call_count, 2)
            self.assertEqual(result["shadow"], [{"tick": 4}])
            self.assertEqual(result["model_sha256"], digests)

            verify.side_effect = [digests, {**digests, "owm": "c" * 64}]
            with self.assertRaisesRegex(ValueError, "changed while"):
                run_opening(*args, second_army=True, shadow_models=folder)
            verify.side_effect = None
            run.return_value = SimpleNamespace(stdout='{"shadow":[]}')
            with self.assertRaisesRegex(ValueError, "shadow list"):
                run_opening(*args, second_army=True, shadow_models=folder)
            run.return_value = SimpleNamespace(stdout="{}")
            with self.assertRaisesRegex(ValueError, "shadow list"):
                run_opening(*args, second_army=True, shadow_models=folder)

    def test_potential_models_require_opening_shadow_prices(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Zerg", 456, [60, 30, 40], 90)
        folder = Path("/tmp/staged models")
        digests = {"neural": "a" * 64, "owm": "b" * 64, "potential": "c" * 64}
        with (
            patch("native_opening.verify_models", return_value=digests) as verify,
            patch(
                "native_opening.subprocess.run",
                return_value=SimpleNamespace(
                    stdout='{"shadow":[{"tick":4,"shadow_prices":[1,0,0,0,0]}]}'
                ),
            ) as run,
        ):
            result = run_opening(*args, second_army=True, shadow_models=folder)
            self.assertIn(
                f"{folder}/potential.bin:/potential.bin:ro", run.call_args.args[0]
            )
            self.assertEqual(result["model_sha256"], digests)
            with self.assertRaisesRegex(ValueError, "unexpected opening shadow prices"):
                run_opening(*args, second_army=True)
            verify.return_value = {
                name: value for name, value in digests.items() if name != "potential"
            }
            with self.assertRaisesRegex(ValueError, "unexpected opening shadow prices"):
                run_opening(*args, second_army=True, shadow_models=folder)
            verify.return_value = digests
            run.return_value.stdout = '{"shadow":[{"tick":4}]}'
            with self.assertRaisesRegex(ValueError, "invalid opening shadow prices"):
                run_opening(*args, second_army=True, shadow_models=folder)

    def test_assist_skirmish_is_only_forwarded_for_raids(self):
        import sys

        args = (Path(sys.executable), Path(__file__), "Zerg", 790, [540, 260, 900], 90)
        with patch(
            "native_opening.subprocess.run", return_value=SimpleNamespace(stdout="{}")
        ) as run:
            with self.assertRaisesRegex(ValueError, "assist-skirmish requires --raid"):
                run_opening(*args, fronts=1, policy="assist-skirmish")
            run.assert_not_called()
            run_opening(
                *args, second_army=True, raid=[311, 3], policy="assist-skirmish"
            )
            command = run.call_args.args[0]
            self.assertIn("--second-army", command)
            self.assertEqual(
                command[-5:], ["--raid", "311", "3", "--policy", "assist-skirmish"]
            )
