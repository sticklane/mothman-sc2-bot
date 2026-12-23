import hashlib
import json
import shutil
import unittest
import zipfile
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from native_round_review import (
    before_worker_loss,
    compare_rounds,
    paired_game,
    require_four_exits,
    review,
    sha256,
)


class NativeRound(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.folder = root / "runs" / "comparison"
        (self.folder / "replays").mkdir(parents=True)
        self.results = {
            "mothman_mode": "zip",
            "max_game_time": 200,
            "concurrency": 4,
            "matches": [],
        }
        (root / "map").write_bytes(b"map")
        schedule = []
        manifest = {
            "map": {"path": "map", "sha256": sha256(root / "map")},
            "slots": {},
            "release_snapshot": "control",
            "matchplay_sha256": "binary",
        }
        self.games = {}
        for i, race in enumerate("PTZX"):
            name = "Mothman-" + race
            names = [name, name + "2"]
            replay = self.folder / "replays" / name
            replay.write_bytes(name.encode())
            self.games[replay] = {
                "names": names,
                "end": 200,
                "map": "Test Map",
                "born": [],
                "buildings": [],
                "kills": [],
                "bases": {
                    "1": [race if i != 3 else "Z", 1, 1],
                    "2": [race if i != 3 else "P", 20, 20],
                },
                "result": [0, 0],
            }
            for n in names:
                (root / n).write_bytes(n.encode())
            manifest["slots"][name] = {
                "rust_archive": name,
                "rust_archive_sha256": sha256(root / name),
                "racket_archive": names[1],
                "racket_archive_md5": hashlib.md5(
                    names[1].encode(), usedforsecurity=False
                ).hexdigest(),
            }
            schedule.append(
                {"bot": name, "opponent": names[1], "map": "TestMap", "random_seed": i}
            )
            self.results["matches"].append(
                {
                    "bot1": name,
                    "bot2": names[1],
                    "game_steps": 200,
                    "map": "TestMap",
                    "random_seed": i,
                    "raw_result": "Tie",
                    "outcome": "Tie",
                    "exit_code": 0,
                    "timed_out": False,
                    "replay_path": str(replay),
                    "bot1_avg_step_ms": 0.5,
                    "bot2_avg_step_ms": 8.1,
                }
            )
        (root / "matches.json").write_text(json.dumps(schedule))
        manifest["matches_sha256"] = sha256(root / "matches.json")
        (root / "comparison_manifest.json").write_text(json.dumps(manifest))
        self.commands = self.enterContext(
            patch("native_round_review.check_commands", return_value=[])
        )
        self.enterContext(
            patch(
                "native_round_review.parse_losses", side_effect=self.games.__getitem__
            )
        )

    def run_review(self):
        (self.folder / "results.json").write_text(json.dumps(self.results))
        return review(self.folder)

    def add_terminal_logs(self):
        (self.folder / "logs").mkdir()
        for row in self.results["matches"]:
            name = row["bot1"]
            replay = Path(row["replay_path"])
            log = self.folder / "logs" / f"{replay.stem}_{name}.log"
            race = self.games[replay]["bases"]["1"][0]
            log.write_text(
                json.dumps(
                    {
                        "player_id": 1,
                        "end_tick": 200,
                        "result": "Limit",
                        "race": {"P": "Protoss", "T": "Terran", "Z": "Zerg"}[race],
                    }
                )
            )
            row["our_log_path"] = str(log)

    def test_single_candidate_cross_race_round_is_distinct_and_verified(self):
        root = self.folder.parents[1]
        candidate = "Mothman-Z"
        self.results["concurrency"] = 3
        rows = self.results["matches"]
        rows.pop()
        for row in rows:
            game = self.games[Path(row["replay_path"])]
            row["bot1"] = game["names"][0] = candidate
            game["bases"]["1"][0] = "Z"
        self.add_terminal_logs()
        schedule = root / "matches.json"
        tasks = json.loads(schedule.read_bytes())[:3]
        schedule.write_text(json.dumps([t | {"bot": candidate} for t in tasks]))
        path = root / "comparison_manifest.json"
        staged = json.loads(path.read_bytes())
        staged.update(candidate=candidate, matches_sha256=sha256(schedule))
        path.write_text(json.dumps(staged))
        with self.assertRaisesRegex(ValueError, "mode"):
            self.run_review()

        def run():
            (self.folder / "results.json").write_text(json.dumps(self.results))
            return review(self.folder, candidate=candidate)

        checked = run()
        self.assertEqual(checked["candidate"], candidate)
        self.assertEqual(
            {g["matchup"] for g in checked["games"].values()}, {"ZvP", "ZvT", "ZvZ"}
        )
        with self.assertRaisesRegex(ValueError, "parallel"):
            require_four_exits(checked)
        rows[0]["bot2"] = "Mothman-T2"
        with self.assertRaisesRegex(ValueError, "fixed v2"):
            run()
        rows[0]["bot2"] = "Mothman-P2"
        game = self.games[Path(rows[0]["replay_path"])]
        game["bases"]["2"][0] = "Z"
        with self.assertRaisesRegex(ValueError, "race mismatch"):
            run()
        game["bases"]["2"][0] = "P"
        self.results["concurrency"] = 1
        with self.assertRaisesRegex(ValueError, "parallel"):
            run()
        self.results["concurrency"] = 3
        Path(rows[0]["our_log_path"]).unlink()
        with self.assertRaisesRegex(ValueError, "exits"):
            run()
        (root / "Mothman-P2").write_bytes(b"modified")
        with self.assertRaisesRegex(ValueError, "archive"):
            run()

    def test_parallel_run_requires_all_four_reports(self):
        self.add_terminal_logs()
        checked = self.run_review()
        require_four_exits(checked)
        with self.assertRaisesRegex(ValueError, "parallel"):
            require_four_exits(checked | {"concurrency": 1})
        Path(self.results["matches"][2]["our_log_path"]).unlink()
        with self.assertRaisesRegex(ValueError, "Mothman-Z"):
            require_four_exits(self.run_review())

    def test_saved_replay_does_not_hide_a_failed_exit_at_the_cap(self):
        self.add_terminal_logs()
        before = self.run_review()["games"]["Mothman-Z"]
        self.assertTrue(before["rust_exit_verified"])
        Path(self.results["matches"][2]["our_log_path"]).write_text(
            'Error: "expected a binary SC2 response"'
        )
        after = self.run_review()["games"]["Mothman-Z"]
        self.assertEqual(after["outcome"], "capped")
        self.assertFalse(after["rust_exit_verified"])
        self.assertEqual(
            paired_game(before, after, [])["unmatched"], ["unverified Rust exit"]
        )

    def test_comparison_excludes_changes_in_spawn_or_draw(self):
        row = {"starts": [[0, 0], [1, 1]], "matchup": "TvZ", "outcome": "Loss"}
        row["rust_exit_verified"] = True
        for key, value in (("starts", [[1, 1], [0, 0]]), ("matchup", "TvP")):
            out = paired_game(row, row | {key: value}, [])
            self.assertEqual(out["unmatched"], [key])
            self.assertNotIn("shared_end", out)

    def test_common_cutoffs_and_identity_checks(self):
        self.add_terminal_logs()
        self.run_review()
        root = self.folder.parents[1]
        second = root / "new"
        shutil.copytree(root, second)
        current = second / "runs/comparison"
        for directory, payload in ((root, b"before"), (second, b"after")):
            manifest = json.loads((directory / "comparison_manifest.json").read_bytes())
            manifest["matchplay_sha256"] = hashlib.sha256(payload).hexdigest()
            for name, spec in manifest["slots"].items():
                with zipfile.ZipFile(directory / name, "w") as archive:
                    archive.writestr("matchplay", payload)
                spec["rust_dry_run"] = {
                    "matchplay_sha256": manifest["matchplay_sha256"]
                }
                spec["rust_archive_sha256"] = sha256(directory / name)
            (directory / "comparison_manifest.json").write_text(json.dumps(manifest))
        for row in self.results["matches"]:
            old = Path(row["replay_path"])
            new = current / "replays" / row["bot1"]
            row["replay_path"] = str(new)
            row["our_log_path"] = str(current / "logs" / Path(row["our_log_path"]).name)
            self.games[old].update(patch="same", build=44)
            self.games[new] = self.games[old] | {
                "kills": [
                    [50, 2, "SCV", 0, 0, None, False],
                    [100, 1, "Probe", 0, 0, None, False],
                ]
            }
        (current / "results.json").write_text(json.dumps(self.results))
        pair = compare_rounds(self.folder, current)["pairs"]["Mothman-P"]
        self.assertEqual(pair["before_first_rust_worker_loss"]["through"], 99)
        self.assertEqual(pair["before_first_rust_worker_loss"]["change"], 50)
        self.assertEqual(pair["shared_end"]["change"], 0)
        manifest["slots"]["Mothman-X"]["rust_dry_run"]["policy"] = {"expand": True}
        (second / "comparison_manifest.json").write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "launch options"):
            compare_rounds(self.folder, current)

    def test_counts_only_confirmed_wins_and_keeps_random_races(self):
        self.results["matches"][0].update(raw_result="Player1Win", outcome="Win")
        next(iter(self.games.values()))["result"] = [1, 2]
        games = self.run_review()["games"]
        self.assertEqual(games["Mothman-P"]["outcome"], "Win")
        self.assertEqual(games["Mothman-X"]["matchup"], "ZvP")
        self.assertEqual(games["Mothman-X"]["outcome"], "capped")

    def test_rejects_a_fault_silent_bot_or_early_tie(self):
        row = self.results["matches"][0]
        for key, value in [
            ("raw_result", "Player2Crash"),
            ("exit_code", 1),
            ("random_seed", 42),
            ("outcome", "Loss"),
        ]:
            with (
                self.subTest(key=key),
                patch.dict(row, {key: value}),
                self.assertRaises(ValueError),
            ):
                self.run_review()
        with (
            patch.dict(self.results, {"max_game_time": 300}),
            self.assertRaisesRegex(ValueError, "early tie"),
        ):
            self.run_review()
        self.commands.return_value = [2]
        with self.assertRaisesRegex(ValueError, "participation"):
            self.run_review()

    def test_extra_controller_tick_needs_the_corresponding_terminal_log(self):
        row = self.results["matches"][0]
        row.update(raw_result="Player2Win", outcome="Loss", game_steps=201)
        next(iter(self.games.values()))["result"] = [2, 1]
        log = self.folder / "logs" / "Mothman-P_Mothman-P.log"
        log.parent.mkdir()
        row["our_log_path"] = str(log)
        with self.assertRaises(ValueError):
            self.run_review()
        report = {
            "player_id": 1,
            "end_tick": 200,
            "race": "Protoss",
            "result": "Defeat",
        }
        for wrong in (
            {"result": "Victory"},
            {"end_tick": 201},
            {"player_id": 2},
            {"race": "Terran"},
        ):
            log.write_text(json.dumps(report | wrong))
            with self.assertRaises(ValueError):
                self.run_review()
        log.write_text(json.dumps(report))
        game = self.run_review()["games"]["Mothman-P"]
        self.assertEqual((game["loops"], game["controller_loops"]), (200, 201))
        row["game_steps"] = 202
        with self.assertRaises(ValueError):
            self.run_review()

    def test_rejects_mixed_archives_and_incomplete_rounds(self):
        (self.folder.parents[1] / "Mothman-T2").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "archive"):
            self.run_review()
        self.results["matches"].pop()
        with self.assertRaisesRegex(ValueError, "each v1"):
            self.run_review()

    def test_does_not_attribute_late_collapse_to_the_opening(self):
        game = next(iter(self.games.values()))
        game["kills"] = [
            [4, 1, "Zealot", 18, 18, "Immortal", False],
            [5, 1, "Probe", 2, 2, "Zealot", False],
            [5, 1, "Stalker", 18, 18, "Immortal", False],
            [6, 2, "Probe", 20, 20, "Zealot", False],
        ]
        game["born"] = [[0, 1, "SCV"], [1, 1, "SCV"], [4, 2, "Drone"], [5, 2, "Drone"]]
        game["buildings"] = [
            [0, 1, "CommandCenter", 0, 0, 0],
            [2, 1, "CommandCenter", 0, 0, 5],
            [1, 2, "Hatchery", 0, 0, None],
        ]
        early = before_worker_loss(game)
        self.assertEqual(
            early["production"]["rust"], {"new_workers": 1, "completed_town_halls": 1}
        )
        self.assertEqual(
            early["production"]["racket"], {"new_workers": 1, "completed_town_halls": 0}
        )
        self.assertEqual(early["first_worker_loss"], 5)
        self.assertEqual(early["rust_nearer_enemy_start"]["known_value"], 100)
        self.assertEqual(early["racket"]["worker_losses"], 0)
