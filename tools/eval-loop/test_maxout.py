import json
import unittest
from contextlib import nullcontext
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

from maxout import COMBAT_SCORE_FIELDS, main, markdown, placement_report, run_cell
from native_opening import sha256
from test_maxout_review import host


class DrillTests(unittest.TestCase):
    def test_walk_report_keeps_zero_budget_separate_from_impossible(self):
        rows = [{"id": "P-v-T", "later_supply": [{"cap": 46}]}]
        self.assertEqual(placement_report(rows), [])
        for order, budget, cut, late in [(40, 12, 0, 0), (52, 0, 12, 0), (60, None, None, 8)]:
            rows[0]["later_supply"].append({
                "cap": 54, "loops": 24,
                "placement_timing": {
                    "affordable_order": order, "latest_foundation": 52, "observed_walk": 12,
                    "walk_budget": budget, "walk_reduction": cut, "zero_walk_shortfall": late,
                },
            })
        report = "\n".join(placement_report(rows))
        self.assertIn("Earlier order | 1", report)
        self.assertIn("| 52 | 52 | 12 | 0 | 0 |", report)
        self.assertIn("| 60 | 52 | 12 | - | 8 |", report)

    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        out = Path(folder.name)
        binary, map_path = out / "maxout", out / "map.SC2Map"
        replay = out / "T-v-Z.SC2Replay"
        for p in (binary, map_path, replay):
            p.write_bytes(p.name.encode())
        policy = {"gas": True, "expand": True}
        case = {
            "id": "T-v-Z",
            "policy": policy,
            "race": "Terran",
            "opponent": "Zerg",
            "profile": "T",
        }
        self.args = (case, binary, map_path, out, 321, 8, True)
        terminal = {"used": 200, "cap": 200, "enemy": 0}
        self.game = {
            "case": case,
            "host": {
                **host({"enemy": 0}, {"used": 199, "cap": 200, "enemy": 0}, terminal),
                **policy,
                "mode": "host",
                "maxout": True,
                "seed": 321,
                "caps": [540, 260, 900],
                "race": "Terran",
                "requested": "Terran",
                "opponent_requested": "Zerg",
                "loop_limit": 8,
                "player_id": 1,
                "score": {
                    key: {"energy": 0, "life": 0, "shields": 0}
                    for key in ("total_damage_dealt", "total_damage_taken")
                },
                "result": "Maxed",
                "purchases": [],
                "stats": {"rejected": {}, "delayed_errors": {}},
            },
            "guest": {"mode": "idle", "requested": "Zerg", "end_tick": 8, "actions": 0},
            "map": map_path.name,
            "map_sha256": sha256(map_path),
            "binary_sha256": sha256(binary),
            "replay_path": str(replay),
            "replay_sha256": sha256(replay),
        }
        self.trace = out / "T-v-Z.json"
        self.tracker = [
            self.event(
                "SPlayerSetupEvent",
                m_playerId=side,
                m_userId=side - 1,
                m_slotId=side - 1,
            )
            for side in (1, 2)
        ] + [
            self.event(
                "SPlayerStatsEvent",
                m_playerId=side,
                m_stats=dict.fromkeys(COMBAT_SCORE_FIELDS, 0),
            )
            for side in (1, 2)
        ]
        self.commands = [self.command(0)]
        self.archive = SimpleNamespace(read_file=lambda name: name.encode())
        self.replay_races = [b"Terran", b"Zerg"]
        protocol = SimpleNamespace(
            decode_replay_details=lambda _data: {
                "m_playerList": [
                    {"m_observe": 0, "m_race": race} for race in self.replay_races
                ]
            },
            decode_replay_tracker_events=lambda _data: iter(self.tracker),
            decode_replay_game_events=lambda _data: iter(self.commands),
        )
        self.header = {"m_elapsedGameLoops": 8}
        self.streams = self.enterContext(
            patch(
                "maxout._streams",
                side_effect=lambda _path: nullcontext(
                    (self.archive, self.header, protocol)
                ),
            )
        )

    @staticmethod
    def event(kind, tick=0, **data):
        return {"_event": f"NNet.Replay.{kind}", "_gameloop": tick, **data}

    def command(self, user, kind="SCmdEvent"):
        return self.event(kind, 1, _userid={"m_userId": user})

    def review(self):
        self.trace.write_text(json.dumps(self.game))
        return run_cell(*self.args)

    @patch("maxout.maxout_duel.run")
    def test_cached_game_and_failed_maxout(self, launch):
        with self.assertRaises(FileNotFoundError):
            run_cell(*self.args)
        row = self.review()
        self.assertEqual(row["first_used_200"], 8)
        self.assertEqual(row["last_slot_wait"]["total_loops"], 4)
        self.assertIn("T-v-Z.SC2Replay", markdown([row]))
        self.assertIn("Ready at cap", markdown([row]))
        self.assertIn("cap_ready_loops", row["production_readiness"])
        self.game["host"]["result"] = "Limit"
        self.game["host"]["checkpoints"][-1]["used"] = 199
        self.assertIn("0 of 1", markdown([self.review()]))
        launch.assert_not_called()
        self.assertEqual(self.streams.call_count, 2)

    def test_later_deadline_uses_verified_tracker_and_keeps_loop_zero(self):
        game = self.game["host"]
        game["checkpoints"][1].update(cap=192, used=192)
        game["purchases"] = [
            {"ability": 319, "tick": 4, "result": 1, "actors": [10], "target": [3, 4]}
        ]
        tag = {"m_unitTagIndex": 3, "m_unitTagRecycle": 1}
        self.tracker += [
            self.event(
                "SUnitInitEvent", 5, m_controlPlayerId=1, m_unitTypeName=b"SupplyDepot",
                m_x=3, m_y=4, **tag,
            ),
            self.event("SUnitDoneEvent", 7, **tag),
        ]
        row = self.review()
        self.assertEqual(row["later_supply"][0]["deadline"], 0)
        self.assertIn("| SupplyDepot | 4 | 5 | 7 | 0 | 50 |", markdown([row]))
        self.assertNotIn("had enough cash", markdown([row]))
        row["later_supply"][0]["funding"] = {"cost": 50, "margin": -25, "defer_site": 0}
        report = markdown([row])
        self.assertIn("1 had enough cash at the deadline. 0 could still pay", report)
        self.assertIn("raise that count to 1.", report)
        self.assertIn("| 50 | -25 | 0 |", report)
        row["later_supply"][0].update(order=12, deadline=4)
        row["later_supply"][0]["funding"]["partial_order"] = 8
        report = markdown([row])
        self.assertIn("advances total 4 loops", report)
        self.assertIn("| 50 | -25 | 0 | 8 |", report)

    def test_first_supply_timing_keeps_loop_zero_and_missing_receipts_distinct(self):
        game = self.game["host"]
        game["checkpoints"][0].update(used=15, minerals=0)
        game["purchases"] = [{"tick": 0, "ability": 319, "result": 1}]
        row = self.review()
        self.assertEqual(row["first_supply"]["delivery_tick"], 4)
        self.assertIn("| - | 15 at 0 | 4 | 0 | -4 | - |", markdown([row]))
        game["opening_supply"] = {"due": 0, "funded_slot": 0, "forecast": 4}
        report = markdown([self.review()])
        self.assertIn("| 15 at 0 | 0 | 0 | - | 4 | yes |", report)
        self.assertIn("1 of 1 traced openings", report)
        self.assertIn("1 of 1 opening blocks", report)
        game["checkpoints"][0].update(minerals=100, worker_slots=1, idle_producers=1)
        self.assertIn("| worker + army at 0 | -4 | - |", markdown([self.review()]))
        game["purchases"] = []
        legacy = self.review()
        self.assertIsNone(legacy["first_supply"])
        self.assertIn("| unknown |", markdown([row, legacy]))

    def test_opening_table_includes_late_purchases_and_missing_steps(self):
        game = self.game["host"]
        game["checkpoints"][0].update(used=15)
        game["purchases"] = [{"tick": 0, "ability": 319, "result": 1}]
        row = self.review()
        report = markdown([row])
        self.assertIn("Build orders through 50 supply", report)
        self.assertIn("supply-depot #1 due at 14, observed 15", report)
        row["reference"]["opening"] = None
        self.assertNotIn("Build orders through 50 supply", markdown([row]))

    def test_reports_half_supply_loops_and_unknown_legacy_time(self):
        legacy = markdown([self.review()])
        self.assertIn("| Half free (loops) |", legacy)
        self.assertIn("| 4 unknown |", legacy)

        frame = self.game["host"]["checkpoints"][1]
        for halves, expected in ((1, 4), (2, 0)):
            with self.subTest(halves=halves):
                frame["free_supply_halves"] = halves
                row = self.review()
                self.assertEqual(
                    row["last_slot_supply"],
                    {"half_free_loops": expected, "unknown_loops": 0},
                )
                self.assertIn(f"| 0:00 | {expected} | 50 |", markdown([row]))
                self.assertTrue(row["clean"])

    @patch("maxout.maxout_duel.run")
    def test_cli_reports_blocked_maxout_before_failing_gate(self, launch):
        case, binary, map_path, out, seed, _, _ = self.args
        player = self.game["host"]
        player["loop_limit"] = 1344
        self.game["guest"]["end_tick"] = 12
        args = [
            "maxout.py",
            str(binary),
            str(out),
            str(map_path),
            str(out),
            "--seed",
            str(seed),
            "--minutes",
            "1",
            "--review-only",
            "--case",
            case["id"],
        ]

        def run(*extra):
            self.trace.write_text(json.dumps(self.game))
            with (
                patch("maxout.cases", return_value=[case]),
                patch("sys.argv", args + list(extra)),
            ):
                return main()

        self.assertEqual(run(), 0)
        player["checkpoints"][1].update(used=15, cap=15)
        self.assertEqual(run(), 1)
        row = json.loads((out / "selection.json").read_text())[0]
        self.assertEqual(row["result"], "Maxed")
        self.assertFalse(row["clean"])
        self.assertEqual(
            row["supply_at_cap"]["first"],
            {"used": 15, "cap": 15, "start": 4, "end": 8, "loops": 4},
        )
        report = (out / "selection.md").read_text()
        self.assertIn(
            "0 of 1 reached 200/200 without a supply block. 1 of 1 reached", report
        )
        self.assertIn("4 to 8 (4 loops)", report)
        self.assertIn("| Opening | Opening ready | Later | Later ready |", report)
        self.assertIn("| [T-v-Z](T-v-Z.json) | 0.18 |", report)
        self.assertEqual(run("--report-only"), 0)
        limit = player["loop_limit"]
        timeout = host(*([{"enemy": 0}] * (limit // 4 + 1)))
        player.update(
            result="Limit", checkpoints=timeout["checkpoints"], end_tick=limit
        )
        self.game["guest"]["end_tick"] = limit
        self.header["m_elapsedGameLoops"] = limit
        self.assertEqual(run("--report-only"), 1)
        launch.assert_not_called()

    @patch("maxout.run_cell")
    def test_macro_book_cli_selects_all_standard_fixed_and_pinned_profiles(self, run):
        _, binary, map_path, out, *_ = self.args
        races = ("Protoss", "Terran", "Zerg")
        matrix = [
            {
                "id": f"{profile_id}-v-{opponent[0]}",
                "profile": profile,
                "race": race,
                "opponent": opponent,
            }
            for race in races
            for opponent in races
            for profile, profile_id in (
                (race[0], race[0]),
                ("X", f"X-{race[0]}"),
                (f"{race[0]}R", f"{race[0]}R"),
                ("XR", f"XR-{race[0]}"),
            )
        ]
        run.side_effect = lambda cell, *_: {**cell, "clean": True}
        args = ["maxout.py", str(binary), str(out), str(map_path), str(out)]
        with (
            patch("maxout.cases", return_value=matrix),
            patch("maxout.markdown", return_value="fixture"),
            patch("sys.argv", args + ["--macro-books"]),
        ):
            self.assertEqual(main(), 0)
        rows = json.loads((out / "matrix.json").read_text())
        self.assertEqual(len(rows), 18)
        self.assertEqual({r["profile"] for r in rows}, {"P", "T", "Z", "X"})
        self.assertEqual(len({r["play_book"] for r in rows}), 9)
        pinned = next(r for r in rows if r["id"] == "X-T-v-Z")
        fixed = next(r for r in rows if r["id"] == "T-v-Z")
        self.assertEqual(pinned["play_book"], fixed["play_book"])

    @patch("maxout.maxout_duel.run")
    def test_named_book_launch_and_cache_validate_both_modes(self, launch):
        case, *args, _ = self.args
        book = "TvZ-REAPER-FE-111-BIO-TANK"
        named = {**case, "play_book": book}
        self.game["host"]["play_book"] = book
        launch.return_value = self.game
        row = run_cell(named, *args, False)
        self.assertEqual(launch.call_args.kwargs, {"play_book": book})
        self.assertEqual(row["play_book"], book)
        self.assertIn("| Case | Macro book |", markdown([row]))
        self.assertIn(f"| {book} |", markdown([row]))
        self.assertEqual(run_cell(named, *args, True)["play_book"], book)
        self.replay_races[1] = b"Protoss"
        with self.assertRaisesRegex(ValueError, "replay participants"):
            run_cell(named, *args, True)
        self.replay_races[1] = b"Zerg"
        with self.assertRaisesRegex(ValueError, "inputs or replay changed"):
            run_cell(case, *args, True)

        del self.game["host"]["play_book"]
        self.trace.write_text(json.dumps(self.game))
        with self.assertRaisesRegex(ValueError, "macro book"):
            run_cell(named, *args, True)
        self.game["case"] = case
        self.review()
        with self.assertRaisesRegex(ValueError, "inputs or replay changed"):
            run_cell(named, *args, True)
        self.game["host"]["play_book"] = book
        with self.assertRaisesRegex(ValueError, "unexpected maxout macro book"):
            self.review()
        launch.assert_called_once()

    def test_invalidating_stale_and_contaminated_games(self):
        h = self.game["host"]
        for key, value in (
            ("seed", 999),
            ("opponent_requested", "Terran"),
            ("rush_goal", True),
        ):
            with (
                self.subTest(key=key),
                patch.dict(h, {key: value}),
                self.assertRaises(ValueError),
            ):
                self.review()
        h["checkpoints"][1]["used"] = 200
        with self.assertRaisesRegex(ValueError, "first observed"):
            self.review()
        Path(self.game["replay_path"]).write_bytes(b"different")
        with self.assertRaisesRegex(ValueError, "inputs or replay changed"):
            self.review()

    @patch("maxout.maxout_duel.run")
    def test_rejects_guest_or_unmapped_commands_in_new_and_cached_reports(self, launch):
        launch.return_value = self.game
        self.commands.append(self.command(1))
        with self.assertRaisesRegex(ValueError, "non-host unit command"):
            run_cell(*self.args[:-1], False)
        launch.assert_called_once()
        self.commands[-1] = self.command(9, "SCmdUpdateTargetUnitEvent")
        with self.assertRaisesRegex(ValueError, "non-host unit command"):
            run_cell(*self.args)
        launch.assert_called_once()

    def test_rejects_combat_tracker_and_host_damage(self):
        h = self.game["host"]
        h["score"]["total_damage_taken"]["life"] = 5
        with self.assertRaisesRegex(ValueError, "combat damage"):
            self.review()
        h["score"]["total_damage_taken"]["life"] = 0

        unit = {"m_unitTagIndex": 10, "m_unitTagRecycle": 1}
        self.tracker.append(self.event("SUnitBornEvent", m_controlPlayerId=1, **unit))
        self.tracker.append(self.event("SUnitDiedEvent", 4, m_killerPlayerId=2, **unit))
        with self.assertRaisesRegex(ValueError, "combat death"):
            self.review()
        self.tracker[-1]["m_killerPlayerId"] = None
        self.review()  # Unattributed removals are normal for consumed Zerg units.

        score = self.tracker[2]["m_stats"]
        score[COMBAT_SCORE_FIELDS[0]] = 50
        with self.assertRaisesRegex(ValueError, "combat score"):
            self.review()

    def test_rejects_contact_or_late_guest_production(self):
        self.game["host"]["checkpoints"][1]["enemy"] = 1
        with self.assertRaisesRegex(ValueError, "enemy contact"):
            self.review()
        self.game["host"]["checkpoints"][1]["enemy"] = 0
        self.tracker.append(
            self.event(
                "SUnitInitEvent",
                4,
                m_controlPlayerId=2,
                m_unitTagIndex=10,
                m_unitTagRecycle=1,
            )
        )
        with self.assertRaisesRegex(ValueError, "idle guest acquired"):
            self.review()

    def test_rejects_wrong_clock_or_missing_replay_stream(self):
        self.header["m_elapsedGameLoops"] = 12
        with self.assertRaisesRegex(ValueError, "replay duration"):
            self.review()
        self.header["m_elapsedGameLoops"] = 8
        self.archive.read_file = lambda name: (
            b"" if name == "replay.game.events" else b"data"
        )
        with self.assertRaisesRegex(ValueError, "required event streams"):
            self.review()
