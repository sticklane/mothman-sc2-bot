import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import rust_entry
import rust_lane
import rust_practice
import scheduler


class PracticeTests(unittest.TestCase):
    def test_entry_pairs_obey_the_configured_parallelism(self):
        archives = {
            name: {side: (None, side) for side in rust_practice.ARMS}
            for name in rust_entry.PROFILES.values()
        }
        with (
            patch.object(rust_practice, "freeze", return_value=archives),
            patch.object(
                rust_entry,
                "run",
                return_value=[{"id": "a"}, {"id": "b", "excluded": ["idle"]}],
            ) as run,
            tempfile.TemporaryDirectory() as out,
        ):
            root = Path(out)
            rust_practice.practice(root, root, rust_practice.ENTRY_BATCH, {}, jobs=3)
            self.assertEqual(run.call_args.kwargs, {"jobs": 3})
            report = json.loads((root / "comparison.json").read_bytes())
            self.assertEqual(report["entries"], [{"id": "a"}])
            self.assertEqual(
                [entry["id"] for entry in report["excluded_entries"]], ["b"]
            )

    def test_entry_name_does_not_also_launch_its_variants(self):
        catalog = json.loads(rust_entry.CATALOG.read_bytes())
        name = "entry-tanuki"
        case = next(c for c in catalog["scenarios"] if c["id"] == name)
        with tempfile.TemporaryDirectory() as out:
            root = Path(out)
            path = root / "fixture.json"
            path.write_text(json.dumps({"scenarios": [case]}))
            (root / "maps").mkdir()
            (root / "maps" / case["map"]).touch()
            archives = {
                p: {"previous": "a", "candidate": "b"}
                for p in rust_entry.PROFILES.values()
            }
            (root / "live-rivals").mkdir()
            (root / "live-rivals/live-rivals.json").write_text(
                json.dumps({"by_race": {"Terran": ["LiveBot"]}})
            )
            for profile in archives:
                (root / profile / "bots").mkdir(parents=True)
            with (
                patch.object(rust_entry, "CATALOG", path),
                patch.object(rust_entry, "CASES", {name: rust_entry.CASES[name]}),
                patch.object(
                    rust_entry, "play_side", side_effect=InterruptedError
                ) as play,
                self.assertRaises(InterruptedError),
            ):
                rust_entry.run(root, root, archives)
            command = play.call_args.args[1]
            self.assertNotIn("--scenario", command)
            self.assertEqual(command[command.index("--opponent") + 1], "self")
            self.assertEqual(command[command.index("--rival") + 1], "LiveBot")
            self.assertEqual(
                command[command.index("--rival-arena") + 1], str(root / "live-rivals")
            )
            self.assertEqual(command[command.index("--scenario-ids") + 1], name)

    def test_duplicate_entry_paths_fail_before_any_game_starts(self):
        catalog = json.loads(rust_entry.CATALOG.read_bytes())
        catalog["scenarios"][-1] = catalog["scenarios"][0]
        with tempfile.TemporaryDirectory() as out:
            root = Path(out)
            path = root / "duplicates.json"
            path.write_text(json.dumps(catalog))
            with (
                patch.object(rust_entry, "CATALOG", path),
                patch.object(rust_entry, "PROFILES", {}),
                patch.object(rust_entry, "play_side") as play,
            ):
                with self.assertRaisesRegex(ValueError, "fixture set"):
                    rust_entry.run(root, root, {}, jobs=3)
                play.assert_not_called()

    def test_retry_only_wrong_spawn_once_keep_failed_capture(self):
        for draws in ([1], [2, 1], [2, 2]):
            with self.subTest(draws=draws), tempfile.TemporaryDirectory() as out:
                root = Path(out)
                arm = root / "fight" / "candidate"
                sides = iter(draws)

                def play(*args, arm=arm, sides=sides, **kwargs):
                    report = {"scenarios": [{"p1_start_xy": [next(sides), 5]}]}
                    (arm / "arena.json").write_text(json.dumps(report))

                with patch.object(
                    rust_entry.subprocess, "run", side_effect=play
                ) as run:
                    result = rust_entry.play_side(arm, ["duel"], [1, 5])
                self.assertEqual(run.call_count, len(draws))
                self.assertEqual(result["scenarios"][0]["p1_start_xy"], [draws[-1], 5])
                rejected = root / "rejected/fight/candidate/arena.json"
                self.assertEqual(rejected.is_file(), len(draws) == 2)
                if rejected.is_file():
                    self.assertEqual(
                        json.loads(rejected.read_bytes())["scenarios"][0][
                            "p1_start_xy"
                        ],
                        [2, 5],
                    )

    def test_zerg_approach_only_varies_the_static_defense(self):
        cases = {
            case["id"]: case
            for case in json.loads(rust_entry.CATALOG.read_bytes())["scenarios"]
        }
        self.assertEqual(cases.keys(), rust_entry.CASES.keys())
        spine = cases["entry-zuli-spine"]
        mobile = cases["entry-zuli-mobile"]
        self.assertEqual(rust_entry.PROFILES[spine["our_race"]], "Mothman-ZR")
        self.assertEqual(rust_entry.CASES[spine["id"]], rust_entry.CASES[mobile["id"]])
        self.assertEqual(rust_entry.forces(spine, "p1"), {"zergling": 12})
        for key in (
            "our_race",
            "enemy_race",
            "map",
            "replay_origin",
            "p1_units",
            "max_loops",
        ):
            self.assertEqual(spine[key], mobile[key])
        self.assertEqual(spine["p2_units"][:-1], mobile["p2_units"])
        self.assertEqual(spine["p2_units"][-1][:2], ["spine-crawler", 1])

    def test_withdrawal_and_close_fight_have_distinct_support(self):
        cases = {
            c["id"]: c for c in json.loads(rust_entry.CATALOG.read_bytes())["scenarios"]
        }
        thin, close = cases["entry-zuli-withdraw"], cases["entry-magannatha"]
        self.assertEqual(rust_entry.forces(thin, "p1"), {"zergling": 6})
        self.assertEqual(
            rust_entry.forces(thin, "p2"), {"zergling": 1, "spine-crawler": 1}
        )
        self.assertEqual(rust_entry.forces(close, "p1"), {"zergling": 8})
        self.assertEqual(
            rust_entry.forces(close, "p2"),
            {"zergling": 3, "spine-crawler": 1, "creep-tumor-burrowed": 1},
        )
        self.assertNotEqual(thin["map"], close["map"])

    def test_bunker_controls_isolate_the_hidden_garrison(self):
        cases = {
            c["id"]: c for c in json.loads(rust_entry.CATALOG.read_bytes())["scenarios"]
        }
        reference = cases["entry-tanuki"]
        for suffix, count in (("full", 4), ("light", 2)):
            name = f"entry-tanuki-{suffix}"
            case = cases[name]
            self.assertEqual(rust_entry.CASES[name], rust_entry.CASES[reference["id"]])
            self.assertEqual(
                case,
                {
                    **reference,
                    "id": name,
                    "description": case["description"],
                    "p2_units": [["scv", 4, -5.0, -11.0]],
                    "p2_loaded_transports": [
                        dict(bunker, cargo=[["marine", count]])
                        for bunker in reference["p2_loaded_transports"]
                    ],
                },
            )
            self.assertEqual(
                rust_entry.forces(case, "p2"),
                {"bunker": 2, "marine": 2 * count, "scv": 4},
            )

    def test_loaded_defense_requires_both_garrisons_and_active_bot(self):
        case = json.loads(rust_entry.CATALOG.read_bytes())["scenarios"][0]
        seed, xy = rust_entry.CASES[case["id"]]
        row = {
            "id": case["id"],
            "challenger": "previous",
            "duel_seed": seed,
            "p1_start_xy": xy,
            "start_loop": 64,
            "p1_ability_accepted": {"23": 3},
            "formation_check": {"displaced": []},
            "p1_start_types": {"zealot": 6},
            "p2_start_types": {"bunker": 2, "marine": 9, "scv": 4},
            "opening_condition": {
                "p2_observed_loop": 64,
                "rosters": [[[73, []]], [[24, [48] * 4], [24, [48] * 4]]],
            },
        }
        self.assertEqual(
            rust_entry.check_start(row, case, "previous"), row["opening_condition"]
        )
        for key, replacement in [
            ("start_loop", 60),
            ("p1_ability_accepted", {}),
            ("p1_start_xy", [0, 0]),
            (
                "opening_condition",
                {"p2_observed_loop": 64, "rosters": [[], [[24, [48] * 4]]]},
            ),
            ("p2_start_types", {"bunker": 2, "marine": 8, "scv": 4}),
        ]:
            with patch.dict(row, {key: replacement}), self.assertRaises(ValueError):
                rust_entry.check_start(row, case, "previous")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.state = {"jobs": {"drill": {"count": 41}}, "active": {}, "revision": "old"}
        self.folder = self.root / "ladder/refresh"
        self.folder.mkdir(parents=True)
        tools = self.root / "tools"
        (tools / "eval-loop").mkdir(parents=True)
        for path in (
            "sc2-tactics-arena.py",
            "eval-loop/rust_entry.json",
            "eval-loop/rust_entry.py",
        ):
            (tools / path).touch()
        self.config = self.root / "rust-practice.json"
        self.config.write_text(json.dumps({"project": str(self.root)}))
        self.pin("a")
        use = patch.object(scheduler, "STATE", self.root)
        use.start()
        self.addCleanup(use.stop)
        scheduler.refresh(self.state, None)

    def pin(self, version):
        (self.folder / "plan.json").write_text(
            json.dumps(
                {
                    "source": "a" * 40,
                    "previous": {"T": "old"},
                    "candidate": {"T": version},
                }
            )
        )

    @patch("scheduler.freeze")
    @patch("scheduler.launch")
    @patch("scheduler.admission", return_value=None)
    @patch("scheduler.shutil.disk_usage")
    @patch("scheduler.signal.signal")
    def test_missing_config_blocks_a_fresh_service_without_loading_racket(
        self, _signal, space, _admit, launch, freeze
    ):
        self.config.unlink()
        space.return_value.free = 100 * 1024**3
        with (
            patch.object(scheduler, "STATUS", self.root / "status.json"),
            patch.object(scheduler, "publish") as publish,
            patch.object(scheduler.time, "sleep", side_effect=InterruptedError),
            self.assertRaises(InterruptedError),
        ):
            scheduler.run(None)
        state = publish.call_args.args[0]
        self.assertTrue(state["rust_only"])
        self.assertIn("rust-practice.json", state["intake_error"])
        launch.assert_not_called()
        freeze.assert_not_called()

    def test_missing_plan_cannot_switch_an_existing_scheduler_to_legacy(self):
        plan = self.state["rust_practice"]
        for file in (self.folder / "plan.json", self.config):
            file.unlink()
            with self.assertRaises(FileNotFoundError):
                scheduler.refresh(self.state, None)
            self.assertIs(self.state["rust_practice"], plan)

    @patch("scheduler.subprocess.Popen")
    def test_only_matched_rust_jobs_advance_the_plan(self, popen):
        s = self.state
        self.assertIsNone(scheduler.choose("cpu", s, 0))
        for number in range(rust_lane.BATCHES):
            self.assertEqual(scheduler.choose("sc2", s, 0), "rust")
            with self.config.open() as lock:
                scheduler.launch("sc2", "rust", s, lock)
                self.assertEqual(popen.call_args.kwargs["pass_fds"], (lock.fileno(),))
            row = s["active"]["sc2"]
            self.assertEqual(row["number"], number)
            self.assertIn("rust_practice.py", popen.call_args.args[0][2])
            (Path(row["path"]) / "comparison.json").write_text("{}")
            scheduler.finish(s, "sc2", 0)
        self.assertEqual(s["jobs"]["drill"], {"count": 41})
        self.assertIsNone(scheduler.choose("sc2", s, 0))
        (self.root / "tools/eval-loop/rust_entry.json").write_text("updated")
        scheduler.refresh(s, None)
        self.assertEqual(scheduler.choose("sc2", s, 0), "rust")
        self.assertEqual(
            rust_lane.prepare(s, s["jobs"]["rust"], self.root)[0]["number"],
            rust_lane.ENTRY_BATCH,
        )
        self.pin("new")
        scheduler.refresh(s, None)
        self.assertEqual(scheduler.choose("sc2", s, 0), "rust")
        self.assertEqual(
            rust_lane.prepare(s, s["jobs"]["rust"], self.root)[0]["number"], 0
        )

    @patch("scheduler.subprocess.Popen")
    def test_failure_backs_off_and_a_missing_report_never_counts(self, _proc):
        s = self.state
        with self.config.open() as lock:
            scheduler.launch("sc2", "rust", s, lock)
        scheduler.finish(s, "sc2", 0)
        self.assertIsNone(scheduler.choose("sc2", s, 0))
        job = s["jobs"]["rust"]
        self.assertNotIn("count", job)
        self.assertEqual(scheduler.choose("sc2", s, job["retry"]), "rust")

    @patch("rust_practice.run_match")
    def test_match_uses_the_archive_policy_and_checks_its_receipt(self, run):
        manifest = {
            "race": "Random",
            "policy": {"rush_goal": True, "expand": True, "gas": True},
            "matchplay_sha256": "abc",
            "caps": {"apm": 123, "epm": 95, "burst_apm": 300},
        }
        args = self.root, "previous", ("binary", "zip", manifest), ("level", "Zerg", 23)
        run.return_value = {"binary_sha256": "other", "caps": [123, 95, 300]}
        with self.assertRaisesRegex(ValueError, "executable"):
            rust_practice.play(*args)
        run.return_value = {"binary_sha256": "abc", "caps": [123, 95, 300]}
        game = json.loads(rust_practice.play(*args).read_bytes())
        self.assertEqual(game["archive_sha256"], "zip")
        self.assertEqual(
            run.call_args.args[2:6], ("Random", 23, [123, 95, 300], "Zerg")
        )
        self.assertTrue(run.call_args.kwargs["rush_goal"])
        self.assertNotIn("wait_for_support", run.call_args.kwargs)
