"""Check micro duel planning and frozen capture validation without launching SC2."""

from argparse import Namespace
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest import TestCase
from unittest.mock import patch

import micro_duels


class MicroDuelsTest(TestCase):
    def setUp(self):
        workspace = TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        self.arena = self.root / "arena"
        self.rival = self.root / "rival"
        for arena in (self.arena, self.rival):
            profiles = []
            for race, suffix in (("P", ""), ("P", "R"), ("T", "")):
                name = f"Mothman-{race}{suffix}"
                folder = arena / "bots" / name
                folder.mkdir(parents=True)
                (folder / name).write_text('#!/bin/sh\nexec ./matchplay --gas "$@"\n')
                profiles.append(
                    {
                        "name": name,
                        "race": race,
                        "entrypoint": name,
                        "type": "cpplinux",
                        "continuous_clock": True,
                    }
                )
            micro_duels.write_json(arena / "bots" / "roster.json", profiles)
        self.case = {
            "id": "pair-pvt-workers",
            "our_race": "Protoss",
            "enemy_race": "Terran",
            "origin_match_id": "0000123456789",
            "p2_hall_focus_loops": 28,
            "p1_natural_units": [["probe", 10, 0, 0]],
        }
        self.reference = self.root / "reference"
        reference = self.reference / self.case["id"]
        reference.mkdir(parents=True)
        micro_duels.write_json(
            reference / "arena.json",
            {
                "scenarios": [
                    {"id": self.case["id"], "p1_start_xy": [10.5, 20.5]},
                ]
            },
        )
        self.catalog = self.root / "cases.json"
        micro_duels.write_json(
            self.catalog, {"schema_version": 3, "scenarios": [self.case]}
        )
        self.root.joinpath(micro_duels.DEFAULT_MAP).touch()
        self.runner = self.root / "runner.py"
        self.runner.touch()
        self.own = micro_duels.load_roster(self.arena)
        self.rivals = micro_duels.load_roster(self.rival)

    def arguments(self, mode):
        return Namespace(
            mode=mode,
            output=self.root / mode,
            seed=None,
            two_base_release_loop=380,
            map=micro_duels.DEFAULT_MAP,
            maps_dir=self.root,
            repo_dir=self.root,
            runner=self.runner,
            cases=self.catalog,
            arena=self.arena,
            rival_arena=self.rival if mode == "live" else None,
            profile_suffix="R",
            rival_profile_suffix="",
            start_from=self.reference,
            name=["*workers"],
            jobs=2,
            dry_run=True,
        )

    def test_invalid_release_does_not_launch_a_batch(self):
        args = self.arguments("live")
        for value in [0, -4, 379]:
            args.two_base_release_loop = value
            with self.assertRaisesRegex(ValueError, "multiple of four"):
                micro_duels.run(args)
            self.assertFalse(args.output.exists())

    def test_isolated_case_can_use_parent_start(self):
        case = {**self.case, "id": "single", "start_from_id": self.case["id"]}
        target, _, start, _ = micro_duels.prepare_case(
            self.arguments("live"), case, self.own, self.rivals
        )
        self.assertEqual(target.name, "single")
        self.assertEqual(start, [10.5, 20.5])
        with self.assertRaisesRegex(ValueError, "invalid reference"):
            micro_duels.starting_position(self.reference, "../outside")

    def test_live_and_fixed_both_record_inputs_and_reuse_the_reference_start(self):
        for mode in ("live", "fixed"):
            args = self.arguments(mode)
            target, case, start, command = micro_duels.prepare_case(
                args, self.case, self.own, self.rivals
            )
            self.assertEqual(start, [10.5, 20.5])
            self.assertIn("--start-file", command)
            self.assertIn("--capture-inputs", command)
            self.assertEqual(
                command[command.index("--two-base-release-loop") + 1], "380"
            )
            self.assertIn("Mothman-PR", command)
            self.assertEqual(command[command.index("--duel-seed") + 1], str(0x123))
            self.assertEqual(target.name, self.case["id"])
            self.assertFalse(target.exists())
            self.assertEqual("p2_hall_focus_loops" in case, mode == "fixed")
            self.assertEqual("--rival" in command, mode == "live")
            self.assertEqual("self" in command, mode == "live")
        self.assertIn("p2_hall_focus_loops", self.case)

    def test_selects_by_glob_and_rejects_unsafe_or_duplicate_names(self):
        self.assertEqual(
            micro_duels.select_cases(self.catalog, ["pair-*"]), [self.case]
        )
        with self.assertRaisesRegex(ValueError, "did not match"):
            micro_duels.select_cases(self.catalog, ["*wrong"])
        for cases in ([self.case, self.case], [dict(self.case, id="../outside")]):
            bad = self.root / "bad.json"
            bad.write_text(
                micro_duels.json.dumps({"schema_version": 3, "scenarios": cases})
            )
            with self.assertRaisesRegex(ValueError, "scenario id"):
                micro_duels.select_cases(bad, [])

    def test_stage_copies_native_args_and_refuses_existing_output(self):
        binary = self.root / "new-matchplay"
        binary.write_bytes(b"binary fixture")
        out = self.root / "staged"
        micro_duels.stage(self.arena, binary, out)
        roster = micro_duels.load_roster(out)
        self.assertEqual(roster["Mothman-PR"]["sha256"], micro_duels.digest(binary))
        self.assertEqual(
            (out / "bots/Mothman-PR/matchplay").read_bytes(), b"binary fixture"
        )
        wrapper = micro_duels.entrypoint(out, roster["Mothman-PR"])
        self.assertIn('exec ./matchplay --gas "$@"', wrapper.read_text())
        with self.assertRaises(FileExistsError):
            micro_duels.stage(self.arena, binary, out)
        self.assertNotIn("sha256", self.own["Mothman-PR"])

    def test_dry_run_validates_without_creating_output(self):
        args = self.arguments("live")
        with patch("builtins.print"), patch("micro_duels.subprocess.run") as runner:
            self.assertEqual(micro_duels.run(args), 0)
        runner.assert_not_called()
        self.assertFalse(args.output.exists())

    def test_low_space_fails_each_capture_before_writing_or_launching(self):
        args = self.arguments("live")
        args.dry_run = False
        with (
            patch("micro_duels.storage_guard.ARENA", self.root),
            patch("micro_duels.shutil.disk_usage") as usage,
            patch("micro_duels.subprocess.run") as runner,
            patch("micro_duels.sys.stdout"),
        ):
            usage.return_value.free = 95 * 1024**3
            self.assertEqual(micro_duels.run(args), 1)
        runner.assert_not_called()
        self.assertFalse((args.output / self.case["id"]).exists())
        report = micro_duels.read_json(args.output / "summary.jsonl")
        self.assertEqual(report["status"], "failed")
        self.assertIn("96 GiB", report["error"])

    def test_separate_temp_volume_does_not_need_the_arena_reserve(self):
        with (
            patch("micro_duels.storage_guard.ARENA") as arena,
            patch("micro_duels.shutil.disk_usage") as usage,
        ):
            arena.stat.return_value.st_dev = self.root.stat().st_dev + 1
            micro_duels.require_capture_space(self.root)
            usage.assert_not_called()

    def test_completed_capture_is_bound_to_the_scenario_and_replay(self):
        args = self.arguments("fixed")
        args.output.mkdir()
        plan = micro_duels.prepare_case(args, self.case, self.own, self.rivals)
        target = plan[0]

        def mock_engine(*_args, **_kwargs):
            replay = target / "replays/duel.SC2Replay"
            capture = target / "replays/duel.inputs-test"
            frames = capture / "game-1"
            frames.mkdir(parents=True)
            replay.write_bytes(b"fixture")
            for name in ("info.pb", "data.pb", "8.pb", "sent.json"):
                (frames / name).touch()
            micro_duels.write_json(
                capture / "contacts.json",
                {
                    "games": [
                        {
                            "mid": "game-1",
                            "sha": micro_duels.digest(replay),
                            "name": self.case["id"],
                            "side": 1,
                            "race": "Protoss",
                            "start": 8,
                            "wire_ticks": [4, 8, 12],
                        }
                    ]
                },
            )
            micro_duels.write_json(
                target / "arena.json",
                {
                    "scenarios": [
                        {
                            "id": self.case["id"],
                            "p1_start_xy": [10.5, 20.5],
                            "start_loop": 8,
                            "end_loop": 12,
                            "duel_inputs": capture.name,
                            "two_base_valid": True,
                            "win_type": "econ_fail",
                        }
                    ]
                },
            )
            return SimpleNamespace(returncode=0)

        with (
            patch("micro_duels.storage_guard.ARENA", self.root),
            patch("micro_duels.shutil.disk_usage") as usage,
            patch("micro_duels.subprocess.run", side_effect=mock_engine) as runner,
        ):
            usage.return_value.free = 96 * 1024**3
            self.assertEqual(micro_duels.run_case(plan)["status"], "ok")
            self.assertEqual(micro_duels.run_case(plan)["status"], "failed")
        self.assertEqual(runner.call_count, 1)
        result = micro_duels.read_json(target / "arena.json")["scenarios"][0]
        with self.assertRaisesRegex(ValueError, "requested starting position"):
            micro_duels.validate_capture(
                target, self.case, result, requested_start=[20.5, 10.5]
            )
        with self.assertRaisesRegex(ValueError, "two-base validation failed"):
            micro_duels.validate_capture(
                target, self.case, dict(result, two_base_valid=False)
            )
        (target / "replays/duel.SC2Replay").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "inputs disagree"):
            micro_duels.validate_capture(target, self.case, result)
