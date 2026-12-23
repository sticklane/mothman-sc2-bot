import json
import os
import subprocess
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from duel_review import economy, review
from native_duel import RUN_DUEL, run_duel, validate

CAPS = (540, 260, 900)
OPTIONS = {"gas": True, "expand": False, "cohesion": True}


def reports():
    common = {
        "caps": list(CAPS),
        "end_tick": 1024,
        "loop_limit": 1024,
        "result": "Limit",
        "stats": {},
        "checkpoints": [],
        **OPTIONS,
    }
    return (
        {
            **common,
            "mode": "host",
            "seed": 789,
            "requested": "Terran",
            "race": "Terran",
            "player_id": 1,
        },
        {
            **common,
            "mode": "join",
            "requested": "Protoss",
            "race": "Protoss",
            "player_id": 2,
        },
    )


def lines(*records):
    return "".join(json.dumps(report) + "\n" for report in records)


class NativeDuelTest(unittest.TestCase):
    def test_xc_uses_declared_opponent_and_observed_own_race(self):
        policy = {"gas": True, "expand": True, "auto_opening": True}
        for opponent in ("Protoss", "Terran", "Zerg", "Random"):
            for actual in ("Protoss", "Terran", "Zerg"):
                host, guest = reports()
                host.update(
                    requested=opponent,
                    race="Protoss" if opponent == "Random" else opponent,
                )
                selected = opponent == "Protoss" and actual == "Zerg"
                guest.update(
                    requested="Random",
                    race=actual,
                    opponent_requested=opponent,
                    twelve_pool=selected,
                    **policy,
                )

                def check(host=host, guest=guest, opponent=opponent):
                    validate(
                        lines(host, guest),
                        opponent,
                        "Random",
                        CAPS,
                        1024,
                        OPTIONS,
                        guest_archive_policy=policy,
                    )

                with self.subTest(opponent=opponent, actual=actual):
                    check()
                    guest["twelve_pool"] = not selected
                    with self.assertRaises(ValueError):
                        check()
                    guest.update(twelve_pool=selected, opponent_requested="unknown")
                    with self.assertRaises(ValueError):
                        check()

    def test_only_the_bound_zerg_guest_can_report_a_pool(self):
        host, guest = reports()
        policy = {"gas": True, "expand": True, "twelve_pool": True}
        guest.update(requested="Zerg", race="Zerg", **policy)

        def check(binding, race="Zerg"):
            validate(
                lines(host, guest),
                "Terran",
                race,
                CAPS,
                1024,
                OPTIONS,
                guest_archive_policy=binding,
            )

        check(policy)
        with self.assertRaisesRegex(ValueError, "requires Zerg"):
            check(policy, "Random")
        for changed in (
            {"gas": True, "expand": True},
            policy | {"gas": False},
            policy | {"twelve_pool": 1},
            policy | {"extra": True},
        ):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                check(changed)
        guest["twelve_pool"] = False
        with self.assertRaisesRegex(ValueError, "join report"):
            check(policy)

    def test_pool_only_changes_host_and_requires_explicit_zvp(self):
        with TemporaryDirectory() as root:
            binary, map_path = self.files(root)
            host, guest = reports()
            host.update(
                requested="Zerg",
                race="Zerg",
                expand=True,
                cohesion=False,
                twelve_pool=True,
            )
            guest.update(expand=True, cohesion=False, twelve_pool=False)
            options = {
                "host_race": "Zerg",
                "host_twelve_pool": True,
                "gas": True,
                "expand": True,
            }
            with patch("native_duel.subprocess.run") as execute:
                execute.return_value.stdout = lines(host, guest)
                run_duel(binary, map_path, **options)
                self.assertEqual(execute.call_args.args[0].count("--twelve-pool"), 1)
                guest["twelve_pool"] = True
                execute.return_value.stdout = lines(host, guest)
                with self.assertRaises(ValueError):
                    run_duel(binary, map_path, **options)
                for bad in (
                    {"host_race": "Terran"},
                    {"guest_race": "Zerg"},
                    {"gas": False},
                    {"expand": False},
                    {"cohesion": True},
                ):
                    with self.assertRaises(ValueError):
                        run_duel(binary, map_path, **(options | bad))
                self.assertEqual(execute.call_count, 2)

    def test_host_batch_waves_requires_twelve_pool_and_matching_host_report(self):
        with TemporaryDirectory() as root:
            binary, map_path = self.files(root)
            host, guest = reports()
            host.update(
                requested="Zerg",
                race="Zerg",
                expand=True,
                cohesion=False,
                twelve_pool=True,
                batch_waves=True,
            )
            guest.update(expand=True, cohesion=False, twelve_pool=False)
            options = {
                "host_race": "Zerg",
                "host_twelve_pool": True,
                "host_batch_waves": True,
                "gas": True,
                "expand": True,
            }
            with patch("native_duel.subprocess.run") as execute:
                with self.assertRaises(ValueError):
                    run_duel(
                        binary, map_path, **(options | {"host_twelve_pool": False})
                    )
                execute.assert_not_called()
                execute.return_value.stdout = lines(host, guest)
                run_duel(binary, map_path, **options)
                command = execute.call_args.args[0]
                shell_args = command[command.index(RUN_DUEL) + 2 :]
                self.assertEqual(
                    shell_args[6:9], ["--twelve-pool-batch-waves", "", "--caps"]
                )
                with self.assertRaisesRegex(ValueError, "host report"):
                    run_duel(
                        binary, map_path, **(options | {"host_batch_waves": False})
                    )
                execute.return_value.stdout = lines(host, guest | {"batch_waves": True})
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **options)
                for bad_host in (
                    {key: value for key, value in host.items() if key != "batch_waves"},
                    {**host, "batch_waves": False},
                    {**host, "batch_waves": 1},
                ):
                    execute.return_value.stdout = lines(bad_host, guest)
                    with self.assertRaisesRegex(ValueError, "host report"):
                        run_duel(binary, map_path, **options)

    def test_shell_passes_batch_waves_only_to_host(self):
        with TemporaryDirectory() as root:
            binary, _ = self.files(root)
            binary.write_text(
                "#!/bin/sh\n"
                'if [ "$1" = --host ]; then\n'
                "    echo 'mothman: duel created' >&2\n"
                # Like a real host, stay alive until the guest has started.
                "    while [ ! -e joined ]; do sleep 0.01; done\n"
                "else\n"
                "    touch joined\n"
                "fi\n"
                "printf '%s ' \"$@\"\n"
                "echo\n"
            )
            engine = binary.with_name("engine")
            engine.write_text("#!/bin/sh\nexec sleep 30\n")
            engine.chmod(0o700)
            command = [
                "/bin/sh",
                "-c",
                RUN_DUEL.replace("/matchplay", "./matchplay"),
                "native-duel",
                str(engine),
                "test.SC2Map",
                "789",
                "Zerg",
                "Protoss",
                str(binary),
                "--twelve-pool-batch-waves",
                "",
                "--gas",
                "--expand",
            ]
            run_options = {
                "cwd": root,
                "env": {**os.environ, "TMPDIR": root},
                "timeout": 5,
                "capture_output": True,
                "text": True,
            }
            result = subprocess.run(command, check=True, **run_options)
            host, guest = (line.split() for line in result.stdout.splitlines())
            self.assertEqual(
                host[-4:], ["--twelve-pool", "--batch-waves", "--gas", "--expand"]
            )
            self.assertEqual(guest[-2:], ["--gas", "--expand"])
            self.assertNotIn("--twelve-pool", guest)
            self.assertNotIn("--batch-waves", guest)
            (Path(root) / "joined").unlink()
            command[-4:-2] = ["", "1024"]
            result = subprocess.run(command, check=True, **run_options)
            guest = result.stdout.splitlines()[1].split()
            self.assertEqual(
                guest[-4:], ["--OpponentId", "local-smoke", "--loop-limit", "1024"]
            )

    def test_validate_rejects_wrong_slot_settings_or_missing_record(self):
        host, guest = reports()
        self.assertEqual(
            validate(lines(host, guest), "Terran", "Protoss", CAPS, 1024, OPTIONS)[
                "guest"
            ],
            guest,
        )
        for output in (
            lines(host),
            lines(host, {**guest, "player_id": 1}),
            lines(host, {**guest, "cohesion": False}),
            lines(host, {**guest, "end_tick": 1020}),
        ):
            with self.subTest(output=output), self.assertRaises(ValueError):
                validate(output, "Terran", "Protoss", CAPS, 1024, OPTIONS)

    def test_invokes_one_offline_container_and_enables_options_for_both(self):
        with TemporaryDirectory() as root:
            binary, map_path = self.files(root)
            with patch("native_duel.subprocess.run") as execute:
                execute.return_value.stdout = lines(*reports())
                result = run_duel(binary, map_path, **OPTIONS)
            execute.assert_called_once()
            command = execute.call_args.args[0]
            self.assertEqual(command[:2], ["podman", "run"])
            self.assertEqual(command[command.index("--network") + 1], "none")
            self.assertIn("--pull=never", command)
            self.assertEqual(
                [x for x in command if x.endswith(":/matchplay:ro")],
                [f"{binary}:/matchplay:ro"],
            )
            self.assertIn("--gas", command)
            self.assertIn("--cohesion", command)
            self.assertNotIn("--expand", command)
            self.assertIn("mothman: duel created", RUN_DUEL)
            self.assertLess(
                RUN_DUEL.index("mothman: duel created"),
                RUN_DUEL.index("--LadderServer"),
            )
            self.assertEqual(result["map"], map_path.name)
            self.assertEqual(len(result["binary_sha256"]), 64)

    def test_host_only_change_with_separate_guest_and_replay(self):
        with TemporaryDirectory() as root:
            binary, map_path = self.files(root)
            guest_bin = binary.with_name("alternate")
            guest_bin.write_text("newer")
            guest_bin.chmod(0o700)
            replay = binary.with_name("duel.SC2Replay")
            host, guest = reports()
            guest["cohesion"] = False

            def launch(cmd, **kwargs):
                mounts = [s for s in cmd if s.endswith(":/captures:rw")]
                self.assertEqual(len(mounts), 1)
                self.assertIn(f"{guest_bin}:/guest:ro", cmd)
                (Path(mounts[0].split(":")[0]) / "match.SC2Replay").write_bytes(
                    b"MPQtest"
                )
                return subprocess.CompletedProcess(cmd, 0, stdout=lines(host, guest))

            with patch("native_duel.subprocess.run", side_effect=launch):
                result = run_duel(
                    binary,
                    map_path,
                    gas=True,
                    host_cohesion=True,
                    guest_binary=guest_bin,
                    replay=replay,
                )
            self.assertEqual(replay.read_bytes(), b"MPQtest")
            self.assertEqual(
                result["host"]["opponent_binary_sha256"],
                result["guest"]["binary_sha256"],
            )
            self.assertNotEqual(
                result["host"]["binary_sha256"], result["guest"]["binary_sha256"]
            )
            self.assertEqual(result["replay_sha256"], result["guest"]["replay_sha256"])
            with self.assertRaises(FileExistsError):
                run_duel(binary, map_path, replay=replay)

    def test_replay_checks_both_sides_and_reports_the_actual_lobby_seed(self):
        host, guest = reports()
        for a, b in ((host, guest), (guest, host)):
            a.update(
                opponent=b["race"],
                binary_sha256="build",
                opponent_binary_sha256="build",
                seed=789,
                replay_sha256="r",
                replay_path="duel.SC2Replay",
                map_sha256="m",
                stats=dict.fromkeys(
                    (
                        "first_contact",
                        "army_orders",
                        "charged_events",
                        "rejected",
                        "delayed_errors",
                    )
                ),
            )
        duel = {
            "host": host,
            "guest": guest,
            **{
                k: host[k]
                for k in (
                    "binary_sha256",
                    "seed",
                    "map_sha256",
                    "replay_path",
                    "replay_sha256",
                )
            },
        }
        game = {
            "patch": "4.10",
            "end": 1024,
            "bases": {"1": ["T", 1, 2], "2": ["P", 3, 4]},
            "kills": [],
        }
        with (
            patch("duel_review.replay", return_value=game),
            patch("duel_review.lobby_seed", return_value=123),
            patch("duel_review.completed_review") as check,
        ):
            summary = review(duel)
            self.assertEqual(
                (summary["requested_seed"], summary["lobby_seed"]), (789, 123)
            )
            check.assert_not_called()
            host["result"], guest["result"] = "Victory", "Defeat"
            review(duel)
            self.assertEqual(
                [c.args[0]["player_id"] for c in check.call_args_list], [1, 2]
            )
            guest["replay_sha256"] = "wrong"
            with self.assertRaisesRegex(ValueError, "metadata"):
                review(duel)

    def test_economy_uses_guest_events_and_observation_clock(self):
        stats = {"expansion_complete": 40, "first_advanced": 48, "first_gas_income": 36}
        guest = {
            "player_id": 2,
            "race": "Protoss",
            "gas": True,
            "expand": True,
            "stats": stats,
            "end_tick": 64,
        }
        game = {
            "buildings": [
                [0, 2, "Nexus", 1, 1, 0],
                [8, 1, "Nexus", 5, 5, 34],
                [8, 2, "Nexus", 4, 4, 38],
                [4, 2, "Assimilator", 4, 1, 31],
            ],
            "born": [[37, 1, "Stalker"], [45, 2, "Stalker"]],
        }
        self.assertEqual(economy(guest, game)["completed"], 38)
        for key, tick in [
            ("expansion_complete", 36),
            ("first_advanced", 49),
            ("first_gas_income", 28),
        ]:
            with self.assertRaises(ValueError):
                economy({**guest, "stats": {**stats, key: tick}}, game)
        game["buildings"][2][5] = None
        with self.assertRaisesRegex(ValueError, "expansion"):
            economy(guest, game)

    def test_timeout_cleans_up_the_same_container(self):
        with TemporaryDirectory() as root:
            binary, map_path = self.files(root)
            with (
                patch(
                    "native_duel.subprocess.run",
                    side_effect=[subprocess.TimeoutExpired("podman", 180), None],
                ) as execute,
                self.assertRaises(subprocess.TimeoutExpired),
            ):
                run_duel(binary, map_path)
            command = execute.call_args_list[0].args[0]
            name = command[command.index("--name") + 1]
            self.assertEqual(
                execute.call_args.args[0], ["podman", "rm", "--force", name]
            )

    @staticmethod
    def files(root):
        binary = Path(root) / "matchplay"
        binary.write_text("test")
        binary.chmod(0o700)
        map_path = Path(root) / "test.SC2Map"
        map_path.write_text("test")
        return binary, map_path


if __name__ == "__main__":
    unittest.main()
