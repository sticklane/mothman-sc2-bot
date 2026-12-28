import json
import os
import subprocess
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from duel_review import economy, review
from native_duel import RUN_DUEL, run_duel, validate, validate_front_evidence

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
    def test_mixed_worker_focus_preserves_attack_move_and_checks_explicit_orders(self):
        front = [
            {"kind": 84, "ally": False, "count": 2, "tick": 8},
            {"kind": 73, "ally": False, "count": 1, "tick": 12},
        ]
        plain = {
            "spawned": 3,
            "observed": 3,
            "front_spawned": 3,
            "burrowed_frames": 0,
            "focus": False,
            "issued": 3,
        }
        validate_front_evidence(plain, front, advance=True)
        for focus, kind in (("combat", 48), ("worker", 45)):
            row = [16, 11, 21, kind]
            evidence = dict(
                plain, issued=4, worker_focus=focus, worker_focus_targets=[row]
            )
            settings = {"advance": True, "worker_focus": focus}
            with self.subTest(focus=focus):
                validate_front_evidence(evidence, front, **settings)
                for invalid in (
                    {"issued": 3},
                    {"worker_focus": None},
                    {"worker_focus_targets": []},
                    {"worker_focus_targets": [[12, 11, 21, kind]]},
                    {"worker_focus_targets": [[16, 11, 21, 45 if kind == 48 else 48]]},
                    {"worker_focus_targets": [row, [20, 11, 21, kind]], "issued": 5},
                ):
                    with self.assertRaises(ValueError):
                        validate_front_evidence(evidence | invalid, front, **settings)
                with self.assertRaises(ValueError):
                    validate_front_evidence(evidence, front, advance=True)

    def test_kiting_requires_alternating_orders_from_the_expected_defenders(self):
        front = [{"kind": 53, "ally": False, "count": 1}]
        evidence = {
            "spawned": 1,
            "observed": 1,
            "focus": False,
            "issued": 2,
            "front_spawned": 1,
            "burrowed_frames": 0,
            "kite_orders": [[60, 11, 16], [96, 11, 4]],
        }
        validate_front_evidence(evidence, front, kite=True)
        with self.assertRaises(ValueError):
            validate_front_evidence(evidence, front)
        for steps in (
            [],
            [[60, 11, 16]],
            [[60, 11, 4], [96, 11, 16]],
            [[60, 11, 16], [96, 12, 16]],
            [[60, 11, 16], [60, 11, 4]],
            [[60, 11, 16], [96, 11, 16]],
            [[60, 11, 16], [97, 11, 4]],
        ):
            with self.subTest(steps=steps), self.assertRaises(ValueError):
                validate_front_evidence(
                    dict(evidence, kite_orders=steps), front, kite=True
                )

    def test_kiting_does_not_count_buildings_or_melee_escorts_as_shooters(self):
        front = [{"kind": k, "ally": False, "count": 1} for k in (496, 73, 67)]
        evidence = {
            "spawned": 3,
            "observed": 3,
            "focus": False,
            "issued": 2,
            "front_spawned": 3,
            "burrowed_frames": 0,
            "kite_orders": [[60, 11, 16], [96, 11, 4]],
        }
        validate_front_evidence(evidence, front, kite=True)
        evidence["kite_orders"][1] = [96, 12, 16]
        with self.assertRaisesRegex(ValueError, "unexpected kiting actor"):
            validate_front_evidence(evidence, front, kite=True)

    def test_mixed_front_counts_unordered_scouting_structures(self):
        front = [{"kind": k, "ally": False, "count": 1} for k in (67, 80)]
        evidence = {
            "spawned": 2,
            "observed": 2,
            "focus": False,
            "issued": 1,
            "front_spawned": 2,
            "burrowed_frames": 0,
        }
        validate_front_evidence(evidence, front, advance=True)
        for field in ("observed", "issued"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate_front_evidence({**evidence, field: 0}, front, advance=True)
        with self.assertRaisesRegex(ValueError, "mobile attacker"):
            validate_front_evidence(evidence, front[:1], advance=True)

    def test_base_attack_requires_one_confirmed_order_per_attacker(self):
        front = [{"kind": 105, "ally": False, "count": 2}]
        evidence = {
            "spawned": 2,
            "observed": 2,
            "focus": False,
            "issued": 2,
            "burrowed_frames": 0,
            "front_spawned": 2,
            "base_targets": [[44, 11, 3], [44, 12, 3]],
        }
        validate_front_evidence(evidence, front, advance=True, attack_base=True)
        with self.assertRaises(ValueError):
            validate_front_evidence(evidence, front, advance=True)
        for targets in [[], [[44, 11, 3]] * 2, [[44, 11, 3], [44, 12, 0]]]:
            with self.assertRaises(ValueError):
                validate_front_evidence(
                    dict(evidence, base_targets=targets),
                    front,
                    advance=True,
                    attack_base=True,
                )

    def test_support_wait_archive_reports_the_flag_only_when_enabled(self):
        host, guest = reports()
        guest.update(requested="Zerg", race="Zerg", wait_for_support=True)
        policy = {"gas": True, "expand": False, "wait_for_support": True}

        def check(binding):
            return validate(
                lines(host, guest),
                "Terran",
                "Zerg",
                CAPS,
                1024,
                OPTIONS,
                guest_archive_policy=binding,
            )

        check(policy)
        with self.assertRaisesRegex(ValueError, "requested support wait"):
            check({"gas": True, "expand": False})
        guest["wait_for_support"] = False
        with self.assertRaisesRegex(ValueError, "join report"):
            check(policy)
        del guest["wait_for_support"]
        with self.assertRaisesRegex(ValueError, "join report"):
            check(policy)

    def test_breach_requires_initial_base_orders_and_later_home_orders(self):
        front = [
            {"kind": 105, "ally": True, "count": 2, "tick": 32},
            {"kind": 104, "ally": False, "count": 2, "tick": 40},
            {"kind": 105, "ally": False, "count": 1, "tick": 72},
        ]
        home = [20, 20]
        evidence = {
            "spawned": 3,
            "observed": 3,
            "focus": False,
            "issued": 4,
            "burrowed_frames": 0,
            "front_spawned": 5,
            "base_targets": [[44, 11, 3], [48, 12, 3]],
            "advance_targets": [[64, 11, home], [76, 13, home]],
        }
        settings = {"advance": True, "attack_base": True, "breach_at": 64, "home": home}
        validate_front_evidence(evidence, front, **settings)
        validate_front_evidence(
            dict(evidence, issued=3, advance_targets=[[76, 13, home]]),
            front,
            **settings,
        )
        for altered in (
            {"base_targets": [[44, 11, 3], [64, 12, 3]]},
            {"base_targets": [[44, 11, 3], [48, 12, 9]]},
            {"advance_targets": [[64, 13, home], [76, 11, home]]},
            {"advance_targets": [[64, 11, home], [72, 13, home]]},
            {"advance_targets": [[64, 11, home], [76, 13, [20, 21]]]},
            {"advance_targets": [[64, 11, home]], "issued": 3},
            {"issued": 5},
        ):
            with self.subTest(altered=altered), self.assertRaises(ValueError):
                validate_front_evidence(evidence | altered, front, **settings)
        for invalid in ({"breach_at": 73}, {"breach_at": 72}, {"focus": True}):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                validate_front_evidence(evidence, front, **(settings | invalid))

    def test_stim_changes_only_the_standard_terran_host(self):
        with TemporaryDirectory() as root:
            binary, map_path = self.files(root)
            host, guest = reports()
            for side in (host, guest):
                side.update(
                    expand=True, cohesion=False, support_tech={}, wait_for_support=True
                )
            opts = {
                "gas": True,
                "expand": True,
                "guest_standard_opening": True,
                "host_support": True,
            }
            with patch("native_duel.subprocess.run") as execute:
                for bad in (
                    {"host_support": False},
                    {"guest_standard_opening": False},
                    {"host_race": "Protoss"},
                    {"host_cohesion": True},
                ):
                    with self.subTest(bad=bad), self.assertRaises(ValueError):
                        run_duel(
                            binary, map_path, host_research_stim=True, **(opts | bad)
                        )
                execute.assert_not_called()
                execute.return_value.stdout = lines(host, guest)
                run_duel(binary, map_path, **opts)
                self.assertIn("--support-tech", execute.call_args.args[0])
                self.assertNotIn("--research-stim", execute.call_args.args[0])
                with self.assertRaisesRegex(ValueError, "Stim"):
                    run_duel(binary, map_path, host_research_stim=True, **opts)
                host["research_stim"] = True
                execute.return_value.stdout = lines(host, guest)
                run_duel(binary, map_path, host_research_stim=True, **opts)
                self.assertIn("--research-stim", execute.call_args.args[0])
                execute.return_value.stdout = lines(
                    host, guest | {"research_stim": True}
                )
                with self.assertRaisesRegex(ValueError, "Stim"):
                    run_duel(binary, map_path, host_research_stim=True, **opts)

    def test_standard_zerg_host_can_opt_in_to_waiting_for_support(self):
        with TemporaryDirectory() as directory:
            binary, map_path = self.files(directory)
            host, guest = reports()
            for arm in (host, guest):
                arm.update(expand=True, cohesion=False)
            host.update(requested="Zerg", race="Zerg")
            settings = {
                "host_race": "Zerg",
                "gas": True,
                "expand": True,
                "host_wait_for_support": True,
            }
            with patch("native_duel.subprocess.run") as execute:
                for bad in (
                    {"host_race": "Terran"},
                    {"host_wait_for_support": 1},
                    {"gas": False},
                    {"host_rush_goal": True},
                ):
                    with (
                        self.subTest(bad=bad),
                        self.assertRaisesRegex(ValueError, "standard Zerg"),
                    ):
                        run_duel(binary, map_path, **(settings | bad))
                execute.assert_not_called()
                execute.return_value.stdout = lines(host, guest)
                with self.assertRaisesRegex(
                    ValueError, "missing host wait for support"
                ):
                    run_duel(binary, map_path, **settings)
                host["wait_for_support"] = True
                execute.return_value.stdout = lines(host, guest)
                result = run_duel(binary, map_path, **settings)
                self.assertIs(result["host"]["wait_for_support"], True)
                self.assertIn("--wait-for-support", execute.call_args.args[0])

    def test_support_tech_archive_reports_stats_after_a_random_zerg_draw(self):
        host, guest = reports()
        guest.update(requested="Random", race="Zerg", support_tech={})
        policy = {"gas": True, "expand": False, "support_tech": True}

        def check(binding):
            return validate(
                lines(host, guest),
                "Terran",
                "Random",
                CAPS,
                1024,
                OPTIONS,
                guest_archive_policy=binding,
            )

        check(policy)
        with self.assertRaisesRegex(ValueError, "requested support tech"):
            check({"gas": True, "expand": False})
        guest["support_tech"] = True
        with self.assertRaisesRegex(ValueError, "requested support tech"):
            check(policy)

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

    def test_pool_only_changes_host_and_requires_explicit_races(self):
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
                self.assertNotIn("--env", execute.call_args.args[0])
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

    def test_pool_against_standard_opening_checks_the_local_guest_policy(self):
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
            guest.update(
                expand=True,
                cohesion=False,
                twelve_pool=False,
                support_tech={},
                wait_for_support=True,
            )
            options = {
                "host_race": "Zerg",
                "host_twelve_pool": True,
                "guest_standard_opening": True,
                "gas": True,
                "expand": True,
            }
            with patch("native_duel.subprocess.run") as execute:
                for race in ("Protoss", "Terran", "Zerg"):
                    with self.subTest(race=race):
                        guest.update(requested=race, race=race)
                        if race == "Zerg":
                            del guest["support_tech"]
                        execute.return_value.stdout = lines(host, guest)
                        run_duel(binary, map_path, guest_race=race, **options)
                        command = execute.call_args.args[0]
                        self.assertEqual(command.count("--twelve-pool"), 1)
                        self.assertEqual(
                            command[command.index("--env") + 1],
                            "MOTHMAN_NATIVE_DUEL_STANDARD_GUEST=1",
                        )
                        required = (
                            ("wait_for_support",)
                            if race == "Zerg"
                            else (
                                "support_tech",
                                "wait_for_support",
                            )
                        )
                        for missing in required:
                            incomplete = {
                                key: value
                                for key, value in guest.items()
                                if key != missing
                            }
                            execute.return_value.stdout = lines(host, incomplete)
                            with self.assertRaisesRegex(ValueError, "join report"):
                                run_duel(binary, map_path, guest_race=race, **options)
                        if race == "Zerg":
                            execute.return_value.stdout = lines(
                                host, guest | {"support_tech": {}}
                            )
                            with self.assertRaisesRegex(ValueError, "support tech"):
                                run_duel(binary, map_path, guest_race=race, **options)

    def test_ladder_zerg_rush_vs_standard_guest(self):
        with (
            TemporaryDirectory() as root,
            patch("native_duel.subprocess.run") as execute,
        ):
            binary, map_path = self.files(root)
            host, guest = reports()
            host.update(
                requested="Zerg",
                race="Zerg",
                expand=True,
                cohesion=False,
                rush_goal=True,
            )
            guest.update(
                expand=True, cohesion=False, support_tech={}, wait_for_support=True
            )
            options = {
                "host_race": "Zerg",
                "host_rush_goal": True,
                "guest_standard_opening": True,
                "gas": True,
                "expand": True,
            }
            execute.return_value.stdout = lines(host, guest)
            run_duel(binary, map_path, **options)
            command = execute.call_args.args[0]
            self.assertEqual(command.count("--rush-goal"), 1)
            self.assertNotIn("--twelve-pool", command)
            for bad in (
                {"host_twelve_pool": True},
                {"guest_standard_opening": False},
                {"host_race": "Terran"},
                {"host_cohesion": True},
            ):
                with self.assertRaises(ValueError):
                    run_duel(binary, map_path, **(options | bad))
            self.assertEqual(execute.call_count, 1)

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

    def test_rush_is_explicit_and_host_only(self):
        host, guest = reports()
        host["rush_goal"] = True

        def check(a, b, enabled=True):
            return validate(
                lines(a, b),
                "Terran",
                "Protoss",
                CAPS,
                1024,
                OPTIONS,
                host_rush_goal=enabled,
            )

        check(host, guest)
        with self.assertRaisesRegex(ValueError, "host report"):
            check(host, guest, False)
        with self.assertRaisesRegex(ValueError, "host report"):
            check(reports()[0], guest)
        with self.assertRaisesRegex(ValueError, "join report"):
            check(host, dict(guest, rush_goal=True))

    def test_shell_passes_local_policy_only_to_host(self):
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
            trial = command.copy()
            trial[7] = "Terran"
            trial[10] = "--research-stim"
            result = subprocess.run(trial, check=True, **run_options)
            host, guest = (line.split() for line in result.stdout.splitlines())
            self.assertEqual(
                host[-5:],
                ["--support-tech", "--wait-for-support", "--research-stim", "--gas", "--expand"],
            )
            self.assertNotIn("--research-stim", guest)
            (Path(root) / "joined").unlink()
            command[-4] = "--rush-goal"
            result = subprocess.run(command, check=True, **run_options)
            host, guest = (line.split() for line in result.stdout.splitlines())
            self.assertIn("--rush-goal", host)
            self.assertNotIn("--rush-goal", guest)
            (Path(root) / "joined").unlink()
            command[-4] = "--wait-for-support"
            result = subprocess.run(command, check=True, **run_options)
            host, guest = (line.split() for line in result.stdout.splitlines())
            self.assertIn("--wait-for-support", host)
            self.assertNotIn("--wait-for-support", guest)
            (Path(root) / "joined").unlink()
            command[-4] = "--guard-expansion"
            result = subprocess.run(command, check=True, **run_options)
            host, guest = (line.split() for line in result.stdout.splitlines())
            self.assertIn("--guard-expansion", host)
            self.assertNotIn("--guard-expansion", guest)
            (Path(root) / "joined").unlink()
            command[-4] = "--twelve-pool"
            standard_guest = run_options | {
                "env": run_options["env"] | {"MOTHMAN_NATIVE_DUEL_STANDARD_GUEST": "1"},
            }
            result = subprocess.run(command, check=True, **standard_guest)
            host, guest = (line.split() for line in result.stdout.splitlines())
            self.assertEqual(host[-3:], ["--twelve-pool", "--gas", "--expand"])
            self.assertEqual(
                guest[-4:],
                ["--support-tech", "--wait-for-support", "--gas", "--expand"],
            )
            (Path(root) / "joined").unlink()
            command[8] = "Zerg"
            result = subprocess.run(command, check=True, **standard_guest)
            host, guest = (line.split() for line in result.stdout.splitlines())
            self.assertEqual(host[-3:], ["--twelve-pool", "--gas", "--expand"])
            self.assertEqual(guest[-3:], ["--wait-for-support", "--gas", "--expand"])
            self.assertNotIn("--support-tech", guest)
            self.assertNotIn("--twelve-pool", guest)
            (Path(root) / "joined").unlink()
            command[8] = "Protoss"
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

    def test_archive_and_ordinary_duels_select_shared_start_ports(self):
        script = RUN_DUEL.splitlines()
        selector = script[script.index("start_port=5100") :][:4]
        host = next(line for line in script if line.startswith("/matchplay --host"))
        guests = [line for line in script if line.lstrip().startswith('"$guest_bin"')]
        self.assertIn('--GamePort 5001 --StartPort "$start_port"', host)
        self.assertEqual(len(guests), 2)
        for guest in guests:
            self.assertIn('--GamePort 5002 --StartPort "$start_port"', guest)
        for archive_limit, expected in (("", "5100"), ("1024", "5002")):
            with self.subTest(archive_limit=archive_limit):
                result = subprocess.run(
                    [
                        "/bin/sh",
                        "-c",
                        "\n".join([*selector, 'printf "%s" "$start_port"']),
                    ],
                    env={"archive_loop_limit": archive_limit},
                    check=True,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.stdout, expected)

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

    def test_reaper_target_priority_must_match_the_recording(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            host, guest = self.raid_reports()
            raid = options["raid"]
            spec = json.loads(raid.read_text()) | {"worker_first": True}
            raid.write_text(json.dumps(spec))
            with self.assertRaisesRegex(ValueError, "focused Reaper"):
                run_duel(binary, map_path, **options)
            raid.write_text(json.dumps(spec | {"focus": True}))
            guest["raid"]["focus"] = True
            with (
                patch(
                    "native_duel.subprocess.run",
                    return_value=subprocess.CompletedProcess(
                        [], 0, stdout=lines(host, guest)
                    ),
                ),
                self.assertRaisesRegex(ValueError, "raid evidence"),
            ):
                run_duel(binary, map_path, **options)

    def test_tvt_reaper_raid_opts_in_to_host_support_without_a_zone(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            options.update(host_race="Terran", host_support=True, guard_expansion=False)
            raid = options["raid"]
            spec = json.loads(raid.read_text())
            spec["focus"] = True
            spec["worker_first"] = True
            raid.write_text(json.dumps(spec))

            host, guest = self.raid_reports()
            host.update(requested="Terran", race="Terran", guard_expansion=False)
            guest["raid"].update(focus=True, worker_first=True)
            with patch("native_duel.subprocess.run") as execute:
                for changes, error in (
                    ({"host_support": 1}, "support production"),
                    ({"host_race": "Protoss"}, "support production"),
                    ({"raid": None}, "support production"),
                    ({"guard_expansion": True}, "support production"),
                ):
                    with (
                        self.subTest(changes=changes),
                        self.assertRaisesRegex(ValueError, error),
                    ):
                        run_duel(binary, map_path, **(options | changes))
                raid.write_text(json.dumps(spec | {"worker_first": False}))
                with self.assertRaisesRegex(ValueError, "Liberator drill"):
                    run_duel(binary, map_path, **(options | {"host_support": False}))
                raid.write_text(json.dumps(spec))
                execute.assert_not_called()

                for support in ({}, {"support_tech": {}}, {"wait_for_support": True}):
                    execute.return_value.stdout = lines(host | support, guest)
                    with (
                        self.subTest(support=support),
                        self.assertRaisesRegex(
                            ValueError, "missing host support policy"
                        ),
                    ):
                        run_duel(binary, map_path, **options)
                host.update(support_tech={}, wait_for_support=True)

                def launch(command, **kwargs):
                    mount = next(
                        arg for arg in command if arg.endswith(":/captures:rw")
                    )
                    (Path(mount.split(":")[0]) / "match.SC2Replay").write_bytes(
                        b"MPQtest"
                    )
                    return subprocess.CompletedProcess(
                        command, 0, stdout=lines(host, guest)
                    )

                execute.side_effect = launch
                result = run_duel(binary, map_path, **options)

            command = execute.call_args.args[0]
            self.assertIn(f"{raid}:/raid.json:ro", command)
            shell_args = command[command.index(RUN_DUEL) + 2 :]
            self.assertEqual(
                shell_args[3:8],
                ["Terran", "Terran", "/guest", "--support-tech", ""],
            )
            self.assertEqual(options["replay"].read_bytes(), b"MPQtest")
            self.assertTrue(result["guest"]["raid"]["worker_first"])
            self.assertNotIn("zone_orders", result["guest"]["raid"])

    def test_local_raid_mounts_frozen_inputs_and_checks_host_guard(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            host, guest = self.raid_reports()
            raid, replay = options["raid"], options["replay"]

            def launch(command, **kwargs):
                self.assertIn(f"{raid}:/raid.json:ro", command)
                self.assertIn(f"{options['guest_binary']}:/guest:ro", command)
                shell_args = command[command.index(RUN_DUEL) + 2 :]
                self.assertEqual(
                    shell_args[4:8], ["Terran", "/guest", "--guard-expansion", ""]
                )
                self.assertEqual(shell_args[-2:], ["--study-from", "4"])
                mount = next(arg for arg in command if arg.endswith(":/captures:rw"))
                (Path(mount.split(":")[0]) / "match.SC2Replay").write_bytes(b"MPQtest")
                return subprocess.CompletedProcess(
                    command, 0, stdout=lines(host, guest)
                )

            with patch("native_duel.subprocess.run", side_effect=launch) as execute:
                output = run_duel(binary, map_path, **options)
                self.assertEqual(replay.read_bytes(), b"MPQtest")
                self.assertEqual(output["guest"]["raid"], guest["raid"])
                self.assertEqual(
                    output["host"]["raid_sha256"], output["guest"]["raid_sha256"]
                )
                self.assertEqual(len(output["host"]["raid_sha256"]), 64)
                self.assertTrue(output["host"]["guard_expansion"])
                replay.unlink()
                host["guard_expansion"] = False
                with self.assertRaisesRegex(ValueError, "host report"):
                    run_duel(binary, map_path, **options)
                self.assertFalse(replay.exists())
                host["guard_expansion"] = True
                guest["guard_expansion"] = True
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **options)
                self.assertFalse(replay.exists())
                self.assertEqual(execute.call_count, 3)

    def test_front_raid_checks_persistent_guest_and_host_spawns(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            options.update(host_race="Zerg", guest_race="Zerg", guard_expansion=False)
            host, guest = self.raid_reports()
            host.update(requested="Zerg", race="Zerg", guard_expansion=False)
            guest.update(requested="Zerg", race="Zerg")
            evidence = {
                "spawned": 2,
                "observed": 2,
                "focus": False,
                "issued": 0,
                "burrowed_frames": 2,
                "front_spawned": 8,
            }
            guest["raid"] = evidence
            raid = options["raid"]
            spec = json.loads(raid.read_text())
            defender = spec["waves"][0] | {"kind": 503}
            attacker = defender | {"ally": True, "count": 6, "kind": 105}
            spec.update(waves=[], front=[defender, attacker])
            raid.write_text(json.dumps(spec))

            def launch(command, **kwargs):
                self.assertIn(f"{raid}:/raid.json:ro", command)
                shell_args = command[command.index(RUN_DUEL) + 2 :]
                self.assertEqual(shell_args[3:8], ["Zerg", "Zerg", "/guest", "", ""])
                mount = next(arg for arg in command if arg.endswith(":/captures:rw"))
                (Path(mount.split(":")[0]) / "match.SC2Replay").write_bytes(b"MPQtest")
                return subprocess.CompletedProcess(
                    command, 0, stdout=lines(host, guest)
                )

            with patch("native_duel.subprocess.run", side_effect=launch) as execute:
                output = run_duel(binary, map_path, **options)
                self.assertEqual(output["guest"]["raid"], evidence)
                self.assertEqual(options["replay"].read_bytes(), b"MPQtest")
                options["replay"].unlink()
                for bad in (
                    {"issued": 1},
                    {"observed": 8},
                    {"spawned": 8},
                    {"burrowed_frames": 0},
                    {"front_spawned": 2},
                ):
                    guest["raid"] = evidence | bad
                    with (
                        self.subTest(bad=bad),
                        self.assertRaisesRegex(ValueError, "raid evidence"),
                    ):
                        run_duel(binary, map_path, **options)
                self.assertFalse(options["replay"].exists())
                execute.reset_mock()
                for bad in (
                    {"focus": True},
                    {"waves": [defender]},
                    {"zone": {}},
                    {"front": []},
                ):
                    raid.write_text(json.dumps(spec | bad))
                    with (
                        self.subTest(bad=bad),
                        self.assertRaisesRegex(ValueError, "front drill"),
                    ):
                        run_duel(binary, map_path, **options)
                execute.assert_not_called()

    def test_zone_guest_requires_terran_support_and_both_orders(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            options.update(host_race="Terran", guard_expansion=False)
            host, guest = self.raid_reports()
            host.update(
                requested="Terran",
                race="Terran",
                guard_expansion=False,
                support_tech={},
                wait_for_support=True,
            )
            raid = options["raid"]
            spec = json.loads(raid.read_text())
            spec.update(waves=[], zone={"tick": 40, "release": 464})
            guest["raid"].update(spawned=0, observed=0, issued=0, zone_orders=[44, 464])

            def launch(command, **kwargs):
                self.assertIn("--support-tech", command)
                mount = next(arg for arg in command if arg.endswith(":/captures:rw"))
                (Path(mount.split(":")[0]) / "match.SC2Replay").write_bytes(b"MPQtest")
                return subprocess.CompletedProcess(
                    command, 0, stdout=lines(host, guest)
                )

            with patch("native_duel.subprocess.run", side_effect=launch) as execute:
                with self.assertRaisesRegex(ValueError, "Terran host"):
                    run_duel(binary, map_path, **options)
                execute.assert_not_called()
                raid.write_text(json.dumps(spec))
                run_duel(binary, map_path, **options)
                options["replay"].unlink()
                guest["raid"]["zone_orders"].pop()
                with self.assertRaisesRegex(ValueError, "raid evidence"):
                    run_duel(binary, map_path, **options)
                self.assertFalse(options["replay"].exists())

    def test_early_pair_is_host_only_and_guarded(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            host, guest = self.raid_reports()
            options["early_pair"] = True
            for bad in (
                {"gas": False},
                {"guard_expansion": False},
                {"early_pair": 1},
            ):
                with self.assertRaises(ValueError):
                    run_duel(binary, map_path, **(options | bad))
            with patch("native_duel.subprocess.run") as launch:
                launch.return_value.stdout = lines(host, guest)
                with self.assertRaisesRegex(ValueError, "host report"):
                    run_duel(binary, map_path, **options)
                self.assertIn("--guard-early-pair", launch.call_args.args[0])
                launch.return_value.stdout = lines(
                    host | {"early_pair": True}, guest | {"early_pair": True}
                )
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **options)
                self.assertFalse(options["replay"].exists())

    def test_boost_pair_is_protoss_host_only_and_guarded(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            host, guest = self.raid_reports()
            options["boost_pair"] = True
            for bad in (
                {"host_race": "Random"},
                {"gas": False},
                {"guard_expansion": False},
                {"expand": False},
                {"early_pair": True},
                {"boost_pair": 1},
            ):
                with (
                    self.subTest(bad=bad),
                    self.assertRaisesRegex(ValueError, "boost pair"),
                ):
                    run_duel(binary, map_path, **(options | bad))
            with patch("native_duel.subprocess.run") as launch:
                launch.return_value.stdout = lines(host, guest)
                with self.assertRaisesRegex(ValueError, "host report"):
                    run_duel(binary, map_path, **options)
                command = launch.call_args.args[0]
                self.assertIn("--guard-boost-pair", command)
                self.assertIn(
                    "--guard-boost-pair) host_option=--guard-expansion; host_extra=--boost-pair",
                    command[command.index("-c") + 1],
                )
                launch.return_value.stdout = lines(
                    host | {"boost_pair": True}, guest | {"boost_pair": True}
                )
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **options)
                self.assertFalse(options["replay"].exists())

    def test_guard_step_is_host_only_and_does_not_require_gas(self):
        with TemporaryDirectory() as directory:
            binary, map_path = self.files(directory)
            host, guest = reports()
            for arm in (host, guest):
                arm.update(gas=False, expand=True, cohesion=False)
            host.update(guard_expansion=True, guard_step=True)
            guest["guard_expansion"] = False
            settings = {"expand": True, "guard_expansion": True, "guard_step": True}
            for bad in (
                {"guard_expansion": False},
                {"early_pair": True},
                {"boost_pair": True},
                {"guard_step": 1},
            ):
                with (
                    self.subTest(bad=bad),
                    self.assertRaisesRegex(ValueError, "guard step"),
                ):
                    run_duel(binary, map_path, **(settings | bad))
            with patch("native_duel.subprocess.run") as launch:
                launch.return_value.stdout = lines(host, guest)
                result = run_duel(binary, map_path, **settings)
                self.assertIs(result["host"]["guard_step"], True)
                self.assertNotIn("guard_step", result["guest"])
                command = launch.call_args.args[0]
                self.assertIn("--guard-step", command)
                self.assertIn(
                    "--guard-step) host_option=--guard-expansion; host_extra=--guard-step",
                    RUN_DUEL,
                )
                launch.return_value.stdout = lines(host, guest | {"guard_step": True})
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **settings)

    def test_natural_battery_is_guarded_and_host_only(self):
        with TemporaryDirectory() as directory:
            binary, map_path = self.files(directory)
            host, guest = reports()
            for arm in (host, guest):
                arm.update(expand=True, cohesion=False)
            host.update(
                requested="Protoss",
                race="Protoss",
                guard_expansion=True,
                natural_battery=True,
            )
            guest.update(requested="Terran", race="Terran", guard_expansion=False)
            settings = {
                "host_race": "Protoss",
                "guest_race": "Terran",
                "gas": True,
                "expand": True,
                "guard_expansion": True,
                "natural_battery": True,
            }
            for bad in (
                {"host_race": "Random"},
                {"gas": False},
                {"expand": False},
                {"guard_expansion": False},
                {"early_pair": True},
                {"boost_pair": True},
                {"guard_step": True},
                {"natural_battery": 1},
            ):
                with (
                    self.subTest(bad=bad),
                    self.assertRaisesRegex(ValueError, "natural battery"),
                ):
                    run_duel(binary, map_path, **(settings | bad))
            with patch("native_duel.subprocess.run") as launch:
                launch.return_value.stdout = lines(host, guest)
                result = run_duel(binary, map_path, **settings)
                self.assertIs(result["host"]["natural_battery"], True)
                self.assertNotIn("natural_battery", result["guest"])
                self.assertIn("--natural-battery", launch.call_args.args[0])
                self.assertIn(
                    "--natural-battery) host_option=--guard-expansion; host_extra=--natural-battery",
                    RUN_DUEL,
                )
                launch.return_value.stdout = lines(
                    host, guest | {"natural_battery": True}
                )
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **settings)

    def test_pylon_only_is_guarded_and_host_only(self):
        with TemporaryDirectory() as directory:
            binary, map_path = self.files(directory)
            host, guest = reports()
            for arm in (host, guest):
                arm.update(expand=True, cohesion=False)
            host.update(
                requested="Protoss",
                race="Protoss",
                guard_expansion=True,
                pylon_only=True,
            )
            guest.update(requested="Terran", race="Terran", guard_expansion=False)
            settings = {
                "host_race": "Protoss",
                "guest_race": "Terran",
                "gas": True,
                "expand": True,
                "guard_expansion": True,
                "pylon_only": True,
            }
            for bad in (
                {"natural_battery": True},
                {"host_race": "Terran"},
                {"gas": False},
                {"pylon_only": 1},
            ):
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    run_duel(binary, map_path, **(settings | bad))
            with patch("native_duel.subprocess.run") as launch:
                launch.return_value.stdout = lines(host, guest)
                result = run_duel(binary, map_path, **settings)
                self.assertIs(result["host"]["pylon_only"], True)
                self.assertIn("--pylon-only", launch.call_args.args[0])
                self.assertIn(
                    "--pylon-only) host_option=--guard-expansion; host_extra=--pylon-only",
                    RUN_DUEL,
                )
                launch.return_value.stdout = lines(host, guest | {"pylon_only": True})
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **settings)

    def test_escort_battery_is_a_host_only_natural_battery_modifier(self):
        with TemporaryDirectory() as directory:
            binary, map_path = self.files(directory)
            host, guest = reports()
            for arm in (host, guest):
                arm.update(expand=True, cohesion=False)
            host.update(
                requested="Protoss",
                race="Protoss",
                guard_expansion=True,
                natural_battery=True,
                escort_battery=True,
            )
            guest.update(requested="Terran", race="Terran", guard_expansion=False)
            settings = {
                "host_race": "Protoss",
                "guest_race": "Terran",
                "gas": True,
                "expand": True,
                "guard_expansion": True,
                "natural_battery": True,
                "escort_battery": True,
            }
            for bad in (
                {"natural_battery": False},
                {"escort_battery": 1},
                {"pylon_only": True},
            ):
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    run_duel(binary, map_path, **(settings | bad))
            with patch("native_duel.subprocess.run") as launch:
                launch.return_value.stdout = lines(host, guest)
                result = run_duel(binary, map_path, **settings)
                self.assertIs(result["host"]["escort_battery"], True)
                self.assertIn("--escort-battery", launch.call_args.args[0])
                self.assertIn(
                    "--escort-battery) host_option=--guard-expansion; host_extra=--natural-battery; host_modifier=--escort-battery",
                    RUN_DUEL,
                )
                launch.return_value.stdout = lines(
                    host, guest | {"escort_battery": True}
                )
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **settings)

    def test_pair_supply_is_host_only_with_or_without_escort(self):
        with TemporaryDirectory() as directory:
            binary, map_path = self.files(directory)
            host, guest = reports()
            for arm in (host, guest):
                arm.update(expand=True, cohesion=False)
            host.update(
                requested="Protoss",
                race="Protoss",
                guard_expansion=True,
                natural_battery=True,
                pair_supply=True,
            )
            guest.update(requested="Terran", race="Terran", guard_expansion=False)
            settings = {
                "host_race": "Protoss",
                "guest_race": "Terran",
                "gas": True,
                "expand": True,
                "guard_expansion": True,
                "natural_battery": True,
                "pair_supply": True,
            }
            for bad in (
                {"natural_battery": False},
                {"pair_supply": 1},
                {"pylon_only": True},
            ):
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    run_duel(binary, map_path, **(settings | bad))
            for escort, flag in (
                (False, "--pair-supply"),
                (True, "--escort-pair-supply"),
            ):
                with (
                    self.subTest(escort=escort),
                    patch("native_duel.subprocess.run") as launch,
                ):
                    host["escort_battery"] = escort
                    launch.return_value.stdout = lines(host, guest)
                    result = run_duel(
                        binary, map_path, **settings, escort_battery=escort
                    )
                    self.assertIs(result["host"]["pair_supply"], True)
                    self.assertIn(flag, launch.call_args.args[0])
                    launch.return_value.stdout = lines(
                        host, guest | {"pair_supply": True}
                    )
                    with self.assertRaisesRegex(ValueError, "join report"):
                        run_duel(binary, map_path, **settings, escort_battery=escort)

    def test_pair_budget_is_a_host_only_pair_supply_modifier(self):
        with TemporaryDirectory() as directory:
            binary, map_path = self.files(directory)
            host, guest = reports()
            for arm in (host, guest):
                arm.update(expand=True, cohesion=False)
            host.update(
                requested="Protoss",
                race="Protoss",
                guard_expansion=True,
                natural_battery=True,
                pair_supply=True,
                pair_budget=True,
            )
            guest.update(requested="Terran", race="Terran", guard_expansion=False)
            settings = {
                "host_race": "Protoss",
                "guest_race": "Terran",
                "gas": True,
                "expand": True,
                "guard_expansion": True,
                "natural_battery": True,
                "pair_supply": True,
                "pair_budget": True,
            }
            with self.assertRaisesRegex(ValueError, "pair budget requires pair supply"):
                run_duel(binary, map_path, **(settings | {"pair_supply": False}))
            for escort, flag in (
                (False, "--pair-budget"),
                (True, "--escort-pair-budget"),
            ):
                with (
                    self.subTest(escort=escort),
                    patch("native_duel.subprocess.run") as launch,
                ):
                    host["escort_battery"] = escort
                    launch.return_value.stdout = lines(host, guest)
                    result = run_duel(
                        binary, map_path, **settings, escort_battery=escort
                    )
                    self.assertIs(result["host"]["pair_budget"], True)
                    self.assertIn(flag, launch.call_args.args[0])
                    launch.return_value.stdout = lines(
                        host, guest | {"pair_budget": True}
                    )
                    with self.assertRaisesRegex(ValueError, "join report"):
                        run_duel(binary, map_path, **settings, escort_battery=escort)

    def test_split_fire_is_a_host_only_battery_modifier(self):
        with TemporaryDirectory() as directory:
            binary, map_path = self.files(directory)
            with self.assertRaisesRegex(
                ValueError, "split fire requires natural battery"
            ):
                run_duel(binary, map_path, split_fire=True)
            host, guest = reports()
            for arm in (host, guest):
                arm.update(expand=True, cohesion=False)
            host.update(
                requested="Protoss",
                race="Protoss",
                guard_expansion=True,
                natural_battery=True,
                escort_battery=True,
                pair_supply=True,
                pair_budget=True,
                split_fire=True,
            )
            guest.update(requested="Terran", race="Terran", guard_expansion=False)
            settings = {
                "host_race": "Protoss",
                "guest_race": "Terran",
                "gas": True,
                "expand": True,
                "guard_expansion": True,
                "natural_battery": True,
                "escort_battery": True,
                "pair_supply": True,
                "pair_budget": True,
                "split_fire": True,
            }
            with patch("native_duel.subprocess.run") as launch:
                launch.return_value.stdout = lines(host, guest)
                result = run_duel(binary, map_path, **settings)
                self.assertIs(result["host"]["split_fire"], True)
                self.assertNotIn("split_fire", result["guest"])
                self.assertIn(
                    "--escort-pair-budget-split-fire", launch.call_args.args[0]
                )
                launch.return_value.stdout = lines(host, guest | {"split_fire": True})
                with self.assertRaisesRegex(ValueError, "join report"):
                    run_duel(binary, map_path, **settings)

    def test_retry_only_the_guest_start_mismatch(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            mismatch = subprocess.CalledProcessError(
                1,
                "podman",
                stderr='Error: "raid home differs from the unique opponent map start"\n',
            )
            failure = subprocess.CalledProcessError(
                1, "podman", stderr="missing raid data"
            )
            with (
                patch(
                    "native_duel.subprocess.run", side_effect=[mismatch, failure]
                ) as launch,
                self.assertRaises(subprocess.CalledProcessError) as err,
                patch("sys.stderr"),
            ):
                run_duel(binary, map_path, **options)
            self.assertIs(err.exception, failure)
            self.assertEqual(launch.call_count, 2)
            self.assertFalse(options["replay"].exists())
            with (
                patch("native_duel.subprocess.run", side_effect=mismatch) as launch,
                self.assertRaises(subprocess.CalledProcessError),
                patch("sys.stderr"),
            ):
                run_duel(binary, map_path, **options)
            self.assertEqual(launch.call_count, 8)

    def test_local_raid_rejects_invalid_settings_before_launch(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            outside = map_path.parent.parent.parent / "outside-raid.json"
            outside.write_text(options["raid"].read_text())
            with patch("native_duel.subprocess.run") as execute:
                for invalid in (
                    {"raid": outside},
                    {"raid": binary.with_name("missing.json")},
                    {"guest_binary": binary},
                    {"guest_binary": None},
                    {"host_race": "Zerg"},
                    {"guest_race": "Protoss"},
                    {"study_from": 8},
                    {"gas": False},
                    {"expand": False},
                    {"replay": None},
                    {"cohesion": True},
                    {"host_cohesion": True},
                    {"guard_expansion": 1},
                ):
                    with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                        run_duel(binary, map_path, **(options | invalid))
                execute.assert_not_called()

    def test_local_raid_rejects_missing_evidence_or_changed_spec(self):
        with TemporaryDirectory() as directory:
            binary, map_path, options = self.raid_files(Path(directory))
            host, guest = self.raid_reports()
            with patch("native_duel.subprocess.run") as execute:
                for bad in (
                    {},
                    guest["raid"] | {"issued": 0},
                    guest["raid"] | {"observed": 1},
                    guest["raid"] | {"focus": True},
                    guest["raid"] | {"sentries": 2},
                    {"spawned": 1, "issued": 1},
                ):
                    execute.return_value.stdout = lines(host, guest | {"raid": bad})
                    with (
                        self.subTest(bad=bad),
                        self.assertRaisesRegex(ValueError, "raid evidence"),
                    ):
                        run_duel(binary, map_path, **options)
                self.assertFalse(options["replay"].exists())

            def change_spec(command, **kwargs):
                options["raid"].write_text('{"waves": [{"count": 3}]}')
                return subprocess.CompletedProcess(
                    command, 0, stdout=lines(host, guest)
                )

            with (
                patch("native_duel.subprocess.run", side_effect=change_spec),
                self.assertRaisesRegex(ValueError, "raid file changed"),
            ):
                run_duel(binary, map_path, **options)
            self.assertFalse(options["replay"].exists())

    @staticmethod
    def raid_reports():
        host, guest = reports()
        common = {"gas": True, "expand": True, "cohesion": False, "study": {"start": 4}}
        host.update(requested="Protoss", race="Protoss", guard_expansion=True, **common)
        guest.update(
            requested="Terran",
            race="Terran",
            guard_expansion=False,
            **common,
            raid={
                "spawned": 2,
                "observed": 2,
                "focus": False,
                "sentries": 3,
                "issued": 4,
            },
        )
        return host, guest

    @classmethod
    def raid_files(cls, directory):
        root = directory / "arena"
        maps = root / "maps"
        maps.mkdir(parents=True)
        binary, map_path = cls.files(maps)
        guest = root / "raider"
        guest.write_text("scripted fixture")
        guest.chmod(0o700)
        raid = root / "raid.json"
        raid.write_text(
            json.dumps(
                {
                    "home": [20, 20],
                    "natural": [40, 40],
                    "waves": [
                        {
                            "tick": 8,
                            "dx": 5,
                            "dy": 7,
                            "count": 2,
                            "kind": 49,
                            "ally": False,
                        }
                    ],
                    "focus": False,
                }
            )
        )
        return (
            binary,
            map_path,
            {
                "host_race": "Protoss",
                "guest_race": "Terran",
                "gas": True,
                "expand": True,
                "study_from": 4,
                "guard_expansion": True,
                "guest_binary": guest,
                "raid": raid,
                "replay": root / "duel.SC2Replay",
            },
        )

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
